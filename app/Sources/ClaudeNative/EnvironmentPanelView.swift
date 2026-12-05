import AppKit
import SwiftUI

/// Exact 1:1 clone of Claude.app's right Environment Inspector (env_default & env_context_expanded):
/// Environment, Multi-segment Context breakdown, Connectors, Outputs, and Changes.
struct EnvironmentPanelView: View {
    @Environment(AppState.self) var state
    let tab: OpenTab

    @State private var showInstructions = false
    @State private var showContextDetails = false
    @State private var showConnectors = false
    @State private var showAllOutputs = false

    /// Real numbers from the CLI's `get_context_usage` (the same source as the composer ring);
    /// nil until the first answer arrives.
    private var usage: ContextUsage? { state.contextUsage[tab.id] }
    private var contextPercent: Int { Int((usage?.percentage ?? 0).rounded()) }

    private var shortPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folder = URL(fileURLWithPath: tab.cwd).lastPathComponent
        let shortened = tab.cwd.replacingOccurrences(of: home, with: "~")
        return "\(folder) · \(shortened)"
    }

    /// Files created or modified in this session (1:1 Claude.app "Outputs" section).
    private var outputFiles: [String] {
        _ = tab.transcript.revision
        var seen = Set<String>()
        var files: [String] = []
        for msg in tab.messages.reversed() {
            for block in msg.blocks {
                if case .toolUse(_, let name, let input) = block,
                   ["Write", "Edit", "MultiEdit"].contains(name),
                   let rawPath = input["file_path"]?.stringValue,
                   !rawPath.isEmpty {
                    let rel = rawPath.hasPrefix(tab.cwd + "/")
                        ? String(rawPath.dropFirst(tab.cwd.count + 1))
                        : rawPath
                    if seen.insert(rel).inserted {
                        files.append(rel)
                    }
                }
            }
        }
        return files
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2.z) {
                Text("Environment")
                    .font(.claude(.footnote, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 16.z)
                    .padding(.top, 16.z)
                    .padding(.bottom, 8.z)

                // This computer
                envRow(icon: "laptopcomputer", title: "This computer") {
                    Text(tab.status == .hibernated ? "0 MB" : (tab.status == .running ? "Running" : "Warm"))
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }

                // Workspace folder
                Button(action: {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: tab.cwd)
                }) {
                    envRow(icon: "folder", title: shortPath) {
                        EmptyView()
                    }
                }
                .buttonStyle(.claudeGhost)
                .claudeTooltip(tab.cwd)
                .contextMenu {
                    if tab.sessionId != nil {
                        Button("Choose folder\u{2026}") { state.chooseFolderForSession(tabId: tab.id) }
                    }
                }

                // Git branch row (1:1 env_default!)
                if let branch = tab.gitStatus?.branch, !branch.isEmpty {
                    Button(action: { state.toggleWorkspaceDrawer(tool: .changes) }) {
                        envRow(icon: "arrow.triangle.branch", title: branch) {
                            EmptyView()
                        }
                    }
                    .buttonStyle(.claudeGhost)
                }

                // Instructions (CLAUDE.md)
                Button(action: { withAnimation(ClaudeMotion.reveal) { showInstructions.toggle() } }) {
                    envRow(icon: "doc.plaintext", title: "Instructions", highlighted: showInstructions) {
                        if let path = tab.envInfo?.instructionsPath {
                            Button("Open") {
                                NSWorkspace.shared.open(URL(fileURLWithPath: path))
                            }
                            .buttonStyle(.claudeGhost)
                            .font(.claude(.footnote, weight: .medium))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        } else {
                            Text("Add")
                                .font(.claude(.footnote))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                        }
                    }
                }
                .buttonStyle(.claudeGhost)

                if showInstructions, let preview = tab.envInfo?.instructionsPreview, !preview.isEmpty {
                    Text(preview.prefix(800))
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(10.z)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ClaudeTheme.bgCode)
                        .clipShape(RoundedRectangle(cornerRadius: 8.z))
                        .padding(.horizontal, 14.z)
                        .padding(.vertical, 4.z)
                }

                // Memory -> opens 2-pane Memory modal (1:1 states/memory_modal_1512x949_dark.png!)
                Button(action: { state.showMemoryModal = true }) {
                    envRow(icon: "brain", title: "Memory") {
                        if tab.envInfo?.memoryPath != nil {
                            Text("View")
                                .font(.claude(.caption))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                        } else {
                            EmptyView()
                        }
                    }
                }
                .buttonStyle(.claudeGhost)

                RemoteControlRow(tab: tab)

                // Keep computer awake toggle
                envRow(icon: "display", title: "Keep awake") {
                    Toggle("", isOn: state.binding(\.keepComputerAwake))
                        .toggleStyle(.claude)
                        .labelsHidden()
                }

                dividerLine

                // Context > 42% [pill] + Multi-segment color breakdown bar!
                Button(action: {
                    withAnimation(ClaudeMotion.reveal) { showContextDetails.toggle() }
                    if showContextDetails { state.refreshContextUsage(tabId: tab.id, allowProbe: true) }
                }) {
                    HStack(spacing: 6.z) {
                        Text("Context")
                            .font(.claude(.body, weight: .medium))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                        ClaudeSymbol(showContextDetails ? "chevron.down" : "chevron.right", px: 12)
                            .font(.claude(.micro, weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        Spacer()
                        Text("\(contextPercent)%")
                            .font(.claude(.code, mono: true))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(ClaudeTheme.borderMedium)
                                .frame(width: 24.z, height: 6.z)
                            Capsule()
                                .fill(ClaudeTheme.themeAccentFill)
                                .frame(width: max(3.z, 24.z * CGFloat(contextPercent) / 100.0), height: 6.z)
                        }
                    }
                    .padding(.horizontal, 16.z)
                    .padding(.vertical, 9.z)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudeGhost)

                if showContextDetails {
                    ContextDetails(usage: usage)
                        .padding(.horizontal, 16.z)
                        .padding(.bottom, 8.z)
                }

                // Connectors > N connected
                let connectors = tab.envInfo?.connectors ?? []
                Button(action: { withAnimation(ClaudeMotion.reveal) { showConnectors.toggle() } }) {
                    HStack(spacing: 6.z) {
                        Text("Connectors")
                            .font(.claude(.body, weight: .medium))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                        ClaudeSymbol(showConnectors ? "chevron.down" : "chevron.right", px: 12)
                            .font(.claude(.micro, weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        Spacer()
                        Text("\(connectors.count) connected")
                            .font(.claude(.footnote))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        // Opens the MCP servers dialog (status, reconnect, sign-in per server).
                        ClaudeIcon(glyph: .menu, px: 16, fallback: "ellipsis")
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .frame(width: DT.L.cdsHControlSm, height: DT.L.cdsHControlSm)
                            .contentShape(Rectangle())
                            .onTapGesture { state.showMCPDialog = true }
                    }
                    .padding(.horizontal, 16.z)
                    .padding(.vertical, 9.z)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudeGhost)

                if showConnectors {
                    VStack(alignment: .leading, spacing: 6.z) {
                        if connectors.isEmpty {
                            Text("No MCP servers configured")
                                .font(.claude(.footnote))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                        } else {
                            ForEach(connectors, id: \.self) { name in
                                HStack(spacing: 8.z) {
                                    Text(String(name.prefix(1)).uppercased())
                                        .font(.claude(.micro, weight: .semibold, mono: true))
                                        .foregroundStyle(ClaudeTheme.textSecondary)
                                        .frame(width: 18.z, height: 18.z)
                                        .background(ClaudeTheme.bgHover)
                                        .clipShape(RoundedRectangle(cornerRadius: 4.z))
                                    Text(name)
                                        .font(.claude(.footnote))
                                        .foregroundStyle(ClaudeTheme.textPrimary)
                                    Spacer()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16.z)
                    .padding(.bottom, 8.z)
                }

                // Outputs section (1:1 env_connectors_expanded!)
                if !outputFiles.isEmpty {
                    dividerLine
                    Text("Outputs")
                        .font(.claude(.footnote, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.horizontal, 16.z)
                        .padding(.top, 4.z)
                        .padding(.bottom, 6.z)

                    let limit = showAllOutputs ? outputFiles.count : min(5, outputFiles.count)
                    ForEach(outputFiles.prefix(limit), id: \.self) { relPath in
                        let name = URL(fileURLWithPath: relPath).lastPathComponent
                        Button(action: { state.openFileInDrawer(relPath) }) {
                            envRow(icon: "chevron.left.forwardslash.chevron.right", title: name) {
                                Text("File")
                                    .font(.claude(.caption))
                                    .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.7))
                            }
                        }
                        .buttonStyle(.claudeGhost)
                        .claudeTooltip(relPath)
                    }

                    if outputFiles.count > 5 {
                        Button(action: { withAnimation(ClaudeMotion.snap) { showAllOutputs.toggle() } }) {
                            Text(showAllOutputs ? "Show less" : "Show more")
                                .font(.claude(.footnote))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                                .padding(.horizontal, 18.z)
                                .padding(.vertical, 6.z)
                        }
                        .buttonStyle(.claudeGhost)
                    }
                }

                // Changes section (1:1 env_default bottom!)
                if let git = tab.gitStatus, git.branch != nil {
                    dividerLine
                    Text("Changes")
                        .font(.claude(.footnote, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.horizontal, 16.z)
                        .padding(.top, 4.z)
                        .padding(.bottom, 6.z)

                    Button(action: { state.toggleWorkspaceDrawer(tool: .changes) }) {
                        envRow(
                            icon: "plus.forwardslash.minus",
                            title: URL(fileURLWithPath: tab.cwd).lastPathComponent
                        ) {
                            if git.dirtyCount > 0 {
                                Text("\(git.dirtyCount) changed")
                                    .font(.claude(.caption, weight: .medium, mono: true))
                                    .foregroundStyle(ClaudeTheme.success)
                            } else {
                                Text("Clean")
                                    .font(.claude(.caption))
                                    .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.7))
                            }
                        }
                    }
                    .buttonStyle(.claudeGhost)
                }
            }
            .padding(.bottom, 20.z)
        }
        .background(ClaudeTheme.bgSidebar)
        .onAppear {
            Task {
                await state.refreshEnvironment(tabId: tab.id, cwd: tab.cwd, projectId: tab.projectId)
                await state.refreshGitStatus(tabId: tab.id, cwd: tab.cwd)
            }
        }
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(ClaudeTheme.borderSubtle)
            .frame(height: 1)
            .padding(.vertical, 10.z)
            .padding(.horizontal, 14.z)
    }

    private func envRow<Trailing: View>(
        icon: String,
        title: String,
        highlighted: Bool = false,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 10.z) {
            ClaudeSymbol(icon, px: 14)
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .frame(width: 18.z)
            Text(title)
                .font(.claude(.body, weight: .regular))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6.z)
            trailing()
        }
        .padding(.horizontal, 12.z)
        .padding(.vertical, 8.z)
        .background(
            RoundedRectangle(cornerRadius: 8.z)
                .fill(highlighted ? ClaudeTheme.bgHover.opacity(0.75) : Color.clear)
        )
        .padding(.horizontal, 6.z)
        .contentShape(Rectangle())
    }
}


/// Expanded Context card (reference/panels/env_context_expanded): "42% used" with the window size,
/// a segmented bar, the auto-compact line and one row per category the CLI reports.
private struct ContextDetails: View {
    let usage: ContextUsage?

    /// `--cds-chart-categorical-1..4` (blue, orange, aqua, yellow), Claude.app's chart palette.
    private static let used: [Color] = [
        DT.C.cdsChartCategorical1, DT.C.cdsChartCategorical2, DT.C.cdsChartCategorical3, DT.C.cdsChartCategorical4,
    ]

    private func color(_ c: ContextCategory, usedIndex: Int) -> Color {
        switch c.kind {
        case "free": return DT.C.cdsFillCardHover
        case "buffer", "deferred": return DT.C.cdsBorderStronger
        default: return usedIndex < Self.used.count ? Self.used[usedIndex] : DT.C.cdsTextMuted
        }
    }

    var body: some View {
        if let usage {
            let rows = usage.categories.filter { $0.tokens > 0 || $0.kind == "free" }
            let usedOrder = usage.categories.filter { $0.kind == "used" }.map(\.id)
            let cap = Double(Swift.max(1, usage.maxTokens))
            VStack(alignment: .leading, spacing: 10.z) {
                HStack {
                    Text("\(Int(usage.percentage.rounded()))% used")
                        .font(.claude(.body)).foregroundStyle(ClaudeTheme.textPrimary)
                    Spacer()
                    Text("\(UsageCard.compact(usage.totalTokens)) / \(UsageCard.compact(usage.maxTokens))")
                        .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                }
                GeometryReader { g in
                    HStack(spacing: 1) {
                        ForEach(rows.filter { $0.kind != "free" && $0.kind != "deferred" }) { c in
                            Rectangle().fill(color(c, usedIndex: usedOrder.firstIndex(of: c.id) ?? 99))
                                .frame(width: Swift.max(1, g.size.width * CGFloat(Double(c.tokens) / cap)))
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 3.z)
                .background(Capsule().fill(DT.C.cdsBorder))
                .clipShape(Capsule())
                if usage.isAutoCompactEnabled, let t = usage.autoCompactThreshold {
                    HStack {
                        Text("Auto-compact at").font(.claude(.body)).foregroundStyle(ClaudeTheme.textPrimary)
                        Spacer()
                        Text(UsageCard.compact(t)).font(.claude(.body)).foregroundStyle(ClaudeTheme.textPrimary)
                    }
                    Text("Lower uses less of your limit. Claude summarizes older messages sooner.")
                        .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: 8.z) {
                    ForEach(rows) { c in
                        HStack(spacing: 10.z) {
                            RoundedRectangle(cornerRadius: 3.z, style: .continuous)
                                .fill(color(c, usedIndex: usedOrder.firstIndex(of: c.id) ?? 99))
                                .frame(width: 12.z, height: 12.z)
                            Text(c.name).font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary).lineLimit(1)
                            Spacer(minLength: 6.z)
                            Text(UsageCard.compact(c.tokens).replacingOccurrences(of: ".0", with: ""))
                                .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                            Text(c.kind == "deferred" ? "\u{2013}" : String(format: "%.1f%%", Double(c.tokens) / cap * 100))
                                .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                                .frame(width: 52.z, alignment: .trailing)
                        }
                    }
                }
            }
        } else {
            Text("Loading context").font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
        }
    }
}
