import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

private struct DiffFileSection: Identifiable {
    let id: String
    let filePath: String
    let fileName: String
    let directory: String
    let isNewFile: Bool
    let addedCount: Int
    let removedCount: Int
    let lines: [(num: Int, text: String)]
}

/// 1:1 Pro Split Workspace Drawer (panels/drawer_changes, drawer_files, drawer_terminal):
/// Multi-tab header, collapsible per-file Diff with green accent bar & inline comments,
/// syntax-highlighted 2-pane Files viewer, real openpty zsh Terminal, and embedded WebView Artifact/Browser.
struct WorkspaceDrawerView: View {
    @Environment(AppState.self) var state
    let tab: OpenTab
    @Environment(\.colorScheme) private var colorScheme

    @State private var gitDiff: GitDiffResponse? = nil
    @State private var loadingDiff = false
    @State private var diffFilter = ""
    @State private var collapsedDiffFiles: Set<String> = []
    @State private var commentingKey: String? = nil
    @State private var diffCommentDraft: String = ""
    @State private var hoveredDiffKey: String? = nil

    @State private var projectFiles: [String] = []
    @State private var fileFilter = ""
    @State private var selectedFilePath: String? = nil
    @State private var selectedFileContent: String = ""
    @State private var browserUrl = "http://localhost:3000"

    private var isDark: Bool { colorScheme == .dark }

    private var parsedDiffSections: [DiffFileSection] {
        guard let raw = gitDiff?.diff, !raw.isEmpty else { return [] }
        let allLines = raw.components(separatedBy: "\n")
        var sections: [DiffFileSection] = []
        var currentFile = ""
        var currentLines: [(Int, String)] = []
        var added = 0
        var removed = 0
        var isNew = false
        var lineCounter = 0

        func flush() {
            guard !currentFile.isEmpty else { return }
            let url = URL(fileURLWithPath: currentFile)
            let name = url.lastPathComponent
            let dir = url.deletingLastPathComponent().path
            let cleanDir = (dir == "." || dir == "/") ? "" : dir
            sections.append(DiffFileSection(
                id: currentFile,
                filePath: currentFile,
                fileName: name,
                directory: cleanDir,
                isNewFile: isNew,
                addedCount: added,
                removedCount: removed,
                lines: currentLines
            ))
            currentFile = ""
            currentLines = []
            added = 0
            removed = 0
            isNew = false
            lineCounter = 0
        }

        for line in allLines {
            if line.hasPrefix("diff --git ") {
                flush()
                if let last = line.split(separator: " ").last {
                    currentFile = String(last).replacingOccurrences(of: "b/", with: "")
                }
                continue
            }
            if line.hasPrefix("new file mode") {
                isNew = true
                continue
            }
            if line.hasPrefix("index ") || line.hasPrefix("--- ") || line.hasPrefix("+++ ") {
                if line.hasPrefix("+++ b/") && currentFile.isEmpty {
                    currentFile = String(line.dropFirst(6))
                }
                continue
            }
            if currentFile.isEmpty { currentFile = "working-tree.diff" }
            lineCounter += 1
            if line.hasPrefix("+") { added += 1 }
            else if line.hasPrefix("-") { removed += 1 }
            currentLines.append((lineCounter, line))
        }
        flush()

        let q = diffFilter.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return sections }
        return sections.filter {
            $0.filePath.lowercased().contains(q)
                || $0.lines.contains(where: { $0.text.lowercased().contains(q) })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Multi-Tab Workspace Header (1:1 panels/drawer_changes_1512x949_dark.png!)
            HStack(spacing: 6.z) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4.z) {
                        let openTabs = state.openDrawerTabs.isEmpty && state.activeDrawerTool != .launcher
                            ? [state.activeDrawerTool]
                            : state.openDrawerTabs

                        ForEach(openTabs) { tool in
                            let isActive = state.activeDrawerTool == tool
                            HStack(spacing: 5.z) {
                                Button(action: { selectTool(tool) }) {
                                    HStack(spacing: 5.z) {
                                        ClaudeSymbol(toolIcon(tool), px: 12)
                                            .font(.claude(.caption))
                                        Text(toolTitle(tool))
                                            .font(.claude(.footnote, weight: isActive ? .medium : .regular))
                                    }
                                    .foregroundStyle(isActive ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                }
                                .buttonStyle(.claudeGhost)

                                Button(action: { state.closeDrawerTab(tool) }) {
                                    ClaudeSymbol("xmark", px: 12)
                                        .font(.claude(.micro, weight: .semibold))
                                        .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.75))
                                }
                                .buttonStyle(.claudeGhost)
                            }
                            .padding(.horizontal, 9.z)
                            .padding(.vertical, 5.z)
                            .background(
                                RoundedRectangle(cornerRadius: 7.z)
                                    .fill(isActive ? ClaudeTheme.bgSurface : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7.z)
                                    .stroke(isActive ? ClaudeTheme.borderSubtle : Color.clear, lineWidth: 1)
                            )
                        }

                        // `+` Add Tool Tab menu
                        Menu {
                            Button("Changes (⇧⌘D)") { selectTool(.changes) }
                            Button("Files (⇧⌘F)") { selectTool(.files) }
                            Button("Terminal (⌘J)") { selectTool(.terminal) }
                            Button("Browser / Artifact (⇧⌘B)") { selectTool(.browser) }
                            Button("Side chat (⌘;)") { state.forkActiveSession() }
                            Button("Background tasks") { selectTool(.tasks) }
                            Divider()
                            Button("Launcher Home") { state.activeDrawerTool = .launcher }
                        } label: {
                            ClaudeSymbol("plus", px: 16)
                                .font(.claude(.body, weight: .medium))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                                .frame(width: 26.z, height: 26.z)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                }

                Spacer(minLength: 4.z)

                Button(action: {
                    withAnimation(ClaudeMotion.panel) {
                        state.showWorkspaceDrawer = false
                    }
                }) {
                    ClaudeSymbol("sidebar.right", px: 16)
                        .font(.claude(.heading))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .frame(width: 28.z, height: 28.z)
                }
                .buttonStyle(.claudeGhost)
                .claudeTooltip("Close panel")
            }
            .frame(height: 44.z)
            .padding(.horizontal, 10.z)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            switch state.activeDrawerTool {
            case .launcher:
                launcherView
            case .changes:
                changesView
            case .files:
                filesView
            case .terminal:
                SessionTerminalView(sessionKey: state.terminalKey(for: tab), cwd: tab.cwd)
            case .tasks:
                tasksView
            case .browser:
                browserView
            }
        }
        .background(ClaudeTheme.bgSidebar)
        .onChange(of: state.activeDrawerTool) { _, tool in
            loadDataForTool(tool)
        }
        .onChange(of: state.drawerRequestedFile) { _, req in
            if let f = req {
                openFile(f)
                state.drawerRequestedFile = nil
            }
        }
        .onChange(of: state.drawerRequestedBrowserURL) { _, req in
            if let u = req {
                browserUrl = u
                state.drawerRequestedBrowserURL = nil
            }
        }
        .onAppear {
            loadDataForTool(state.activeDrawerTool)
            if let f = state.drawerRequestedFile {
                openFile(f)
                state.drawerRequestedFile = nil
            }
            if let u = state.drawerRequestedBrowserURL {
                browserUrl = u
                state.drawerRequestedBrowserURL = nil
            }
        }
    }

    // MARK: - Launcher

    private var launcherView: some View {
        VStack(alignment: .leading, spacing: 4.z) {
            DrawerLauncherButton(icon: "plus.forwardslash.minus", title: "Changes", shortcut: "⇧⌘D") { selectTool(.changes) }
            DrawerLauncherButton(icon: "globe", title: "Browser", shortcut: "⇧⌘B") { selectTool(.browser) }
            DrawerLauncherButton(icon: "folder", title: "Files", shortcut: "⇧⌘F") { selectTool(.files) }
            DrawerLauncherButton(icon: "terminal", title: "Terminal", shortcut: "⌘J") { selectTool(.terminal) }
            DrawerLauncherButton(icon: "bubble.left.and.text.bubble.right", title: "Side chat", shortcut: "⌘;") { state.forkActiveSession() }
            DrawerLauncherButton(icon: "diamond", title: "Background tasks", shortcut: "") { selectTool(.tasks) }
        }
        .frame(width: 260.z)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Pro Diff Viewer (1:1 panels/drawer_changes_1512x949_dark.png)

    private var changesView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8.z) {
                if let branch = tab.gitStatus?.branch {
                    HStack(spacing: 5.z) {
                        ClaudeSymbol("arrow.triangle.branch", px: 12)
                            .font(.claude(.caption))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        Text(branch)
                            .font(.claude(.code, weight: .medium, mono: true))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 5.z) {
                    ClaudeSymbol("magnifyingglass", px: 12)
                        .font(.claude(.caption))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    TextField("Filter diff…", text: $diffFilter)
                        .textFieldStyle(.plain)
                        .font(.claude(.footnote))
                }
                .padding(.horizontal, 8.z)
                .padding(.vertical, 4.z)
                .background(ClaudeTheme.bgSurface.opacity(0.65))
                .clipShape(RoundedRectangle(cornerRadius: 6.z))

                Button(action: {
                    if collapsedDiffFiles.count >= parsedDiffSections.count {
                        collapsedDiffFiles.removeAll()
                    } else {
                        collapsedDiffFiles = Set(parsedDiffSections.map(\.id))
                    }
                }) {
                    ClaudeSymbol(collapsedDiffFiles.isEmpty ? "rectangle.compress.vertical" : "rectangle.expand.vertical", px: 12)
                        .font(.claude(.caption))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .buttonStyle(.claudeGhost)
                .claudeTooltip("Collapse / Expand all files")

                Button(action: { loadGitDiff() }) {
                    ClaudeSymbol("arrow.clockwise", px: 12)
                        .font(.claude(.caption))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .buttonStyle(.claudeGhost)
                .claudeTooltip("Refresh git diff")
            }
            .padding(.horizontal, 12.z)
            .padding(.vertical, 8.z)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            if loadingDiff {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !parsedDiffSections.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10.z) {
                        ForEach(parsedDiffSections) { sec in
                            let isCollapsed = collapsedDiffFiles.contains(sec.id)
                            VStack(alignment: .leading, spacing: 0) {
                                // Collapsible file card header with solid left accent bar!
                                HStack(spacing: 0) {
                                    Rectangle()
                                        .fill(sec.isNewFile ? ClaudeTheme.success : ClaudeTheme.accent)
                                        .frame(width: 3.z)

                                    HStack(spacing: 8.z) {
                                        Button(action: {
                                            withAnimation(ClaudeMotion.snap) {
                                                if isCollapsed { collapsedDiffFiles.remove(sec.id) }
                                                else { collapsedDiffFiles.insert(sec.id) }
                                            }
                                        }) {
                                            HStack(spacing: 7.z) {
                                                ClaudeSymbol(isCollapsed ? "chevron.right" : "chevron.down", px: 12)
                                                    .font(.claude(.micro, weight: .semibold))
                                                    .foregroundStyle(ClaudeTheme.textSecondary)
                                                ClaudeSymbol("chevron.left.forwardslash.chevron.right", px: 12)
                                                    .font(.claude(.caption))
                                                    .foregroundStyle(ClaudeTheme.textSecondary)
                                                Text(sec.fileName)
                                                    .font(.claude(.footnote, weight: .semibold))
                                                    .foregroundStyle(ClaudeTheme.textPrimary)
                                                    .lineLimit(1)
                                                if !sec.directory.isEmpty {
                                                    Text(sec.directory)
                                                        .font(.claude(.caption))
                                                        .foregroundStyle(ClaudeTheme.textSecondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                        }
                                        .buttonStyle(.claudeGhost)

                                        Spacer()

                                        if sec.addedCount > 0 {
                                            Text("+\(sec.addedCount)")
                                                .font(.claude(.caption, weight: .medium, mono: true))
                                                .foregroundStyle(ClaudeTheme.success)
                                        }
                                        if sec.removedCount > 0 {
                                            Text("-\(sec.removedCount)")
                                                .font(.claude(.caption, weight: .medium, mono: true))
                                                .foregroundStyle(ClaudeTheme.danger)
                                        }

                                        Button(action: { state.openFileInDrawer(sec.filePath) }) {
                                            ClaudeSymbol("arrow.up.right", px: 12)
                                                .font(.claude(.caption))
                                                .foregroundStyle(ClaudeTheme.textSecondary)
                                        }
                                        .buttonStyle(.claudeGhost)
                                        .claudeTooltip("Open file")
                                    }
                                    .padding(.horizontal, 10.z)
                                    .padding(.vertical, 8.z)
                                }
                                .background(ClaudeTheme.bgSurface.opacity(0.85))

                                if !isCollapsed {
                                    Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)
                                    ScrollView(.horizontal, showsIndicators: true) {
                                        VStack(alignment: .leading, spacing: 0) {
                                            ForEach(sec.lines, id: \.num) { item in
                                                let key = "\(sec.id)#\(item.num)"
                                                VStack(alignment: .leading, spacing: 0) {
                                                    HStack(spacing: 6.z) {
                                                        Button(action: {
                                                            if commentingKey == key { commentingKey = nil }
                                                            else { commentingKey = key; diffCommentDraft = "" }
                                                        }) {
                                                            ClaudeSymbol("plus.circle.fill", px: 12)
                                                                .font(.claude(.caption))
                                                                .foregroundStyle(ClaudeTheme.accent)
                                                                .opacity(hoveredDiffKey == key || commentingKey == key ? 1.0 : 0.0)
                                                        }
                                                        .buttonStyle(.claudeGhost)
                                                        .frame(width: 14.z)

                                                        Text("\(item.num)")
                                                            .font(.claude(.caption, mono: true))
                                                            .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.45))
                                                            .frame(width: 28.z, alignment: .trailing)

                                                        Text(item.text.isEmpty ? " " : item.text)
                                                            .font(.claude(.code, mono: true))
                                                            .foregroundStyle(diffLineColor(item.text))
                                                            .frame(maxWidth: .infinity, alignment: .leading)
                                                    }
                                                    .padding(.horizontal, 8.z)
                                                    .padding(.vertical, 1.5.z)
                                                    .background(diffLineBg(item.text))
                                                    .contentShape(Rectangle())
                                                    .claudeOnHover { inside in
                                                        hoveredDiffKey = inside ? key : (hoveredDiffKey == key ? nil : hoveredDiffKey)
                                                    }

                                                    if commentingKey == key {
                                                        HStack(spacing: 8.z) {
                                                            TextField("Add comment on \(sec.fileName):\(item.num)…", text: $diffCommentDraft)
                                                                .textFieldStyle(.plain)
                                                                .font(.claude(.footnote))
                                                                .padding(.horizontal, 8.z)
                                                                .padding(.vertical, 5.z)
                                                                .background(ClaudeTheme.bgCanvas)
                                                                .clipShape(RoundedRectangle(cornerRadius: 6.z))
                                                                .overlay(RoundedRectangle(cornerRadius: 6.z).stroke(ClaudeTheme.borderMedium, lineWidth: 1))
                                                                .onSubmit {
                                                                    state.addDiffComment(file: sec.filePath, line: item.num, code: item.text, comment: diffCommentDraft)
                                                                    commentingKey = nil
                                                                    diffCommentDraft = ""
                                                                }
                                                            Button("Add comment") {
                                                                state.addDiffComment(file: sec.filePath, line: item.num, code: item.text, comment: diffCommentDraft)
                                                                commentingKey = nil
                                                                diffCommentDraft = ""
                                                            }
                                                            .buttonStyle(.borderedProminent)
                                                            .tint(ClaudeTheme.themeAccentFill)
                                                            .controlSize(.small)
                                                            .disabled(diffCommentDraft.trimmingCharacters(in: .whitespaces).isEmpty)

                                                            Button("Cancel") { commentingKey = nil }
                                                                .buttonStyle(.claudeGhost)
                                                                .font(.claude(.caption))
                                                                .foregroundStyle(ClaudeTheme.textSecondary)
                                                        }
                                                        .padding(8.z)
                                                        .background(ClaudeTheme.bgSurface)
                                                    }
                                                }
                                            }
                                        }
                                        .textSelection(.enabled)
                                        .padding(.vertical, 4.z)
                                    }
                                    .background(ClaudeTheme.bgCode)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 9.z))
                            .overlay(RoundedRectangle(cornerRadius: 9.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                        }
                    }
                    .padding(10.z)
                }
            } else {
                VStack(spacing: 8.z) {
                    ClaudeSymbol("checkmark.circle", px: 24)
                        .font(.claude(.pageTitle, weight: .light))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Text("Working tree clean")
                        .font(.claude(.body))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Pro Syntax-Highlighted 2-Pane Files Viewer (1:1 panels/drawer_files_1512x949_dark.png)

    private var filesView: some View {
        GeometryReader { geo in
            let splitMode = geo.size.width >= 480
            if splitMode {
                HStack(spacing: 0) {
                    filePreviewPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Rectangle().fill(ClaudeTheme.borderSubtle).frame(width: 1)
                    fileListPane
                        .frame(width: 210.z)
                }
            } else {
                if selectedFilePath != nil {
                    filePreviewPane
                } else {
                    fileListPane
                }
            }
        }
    }

    private var filePreviewPane: some View {
        VStack(spacing: 0) {
            if let sel = selectedFilePath {
                HStack(spacing: 8.z) {
                    Button(action: { selectedFilePath = nil }) {
                        ClaudeSymbol("chevron.left", px: 12)
                            .font(.claude(.caption))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .buttonStyle(.claudeGhost)

                    Text(sel)
                        .font(.claude(.code, weight: .medium, mono: true))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(selectedFileContent, forType: .string)
                    }
                    .buttonStyle(.claudeGhost)
                    .font(.claude(.caption))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .padding(.horizontal, 12.z)
                .padding(.vertical, 8.z)
                .background(ClaudeTheme.bgSurface.opacity(0.6))

                Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

                ScrollView([.vertical, .horizontal]) {
                    let ext = URL(fileURLWithPath: sel).pathExtension.lowercased()
                    let nsHighlighted = SyntaxHighlighter.highlight(
                        code: selectedFileContent,
                        language: ext,
                        isDark: isDark,
                        font: MarkdownRenderer.codeFont
                    )
                    let attr = (try? AttributedString(nsHighlighted, including: \.appKit)) ?? AttributedString(selectedFileContent)
                    Text(attr)
                        .textSelection(.enabled)
                        .padding(12.z)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(ClaudeTheme.bgCode)
            } else {
                VStack(spacing: 8.z) {
                    ClaudeSymbol("folder", px: 24)
                        .font(.claude(.pageTitle, weight: .light))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Text("Open files appear here")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Pick a file in the tree, or click a file in Outputs")
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24.z)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var fileListPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6.z) {
                ClaudeSymbol("magnifyingglass", px: 12)
                    .font(.claude(.caption))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                TextField("Filter files…", text: $fileFilter)
                    .textFieldStyle(.plain)
                    .font(.claude(.footnote))
                    .onChange(of: fileFilter) { _, q in loadFiles(query: q) }
            }
            .padding(.horizontal, 10.z)
            .padding(.vertical, 7.z)
            .background(ClaudeTheme.bgSurface.opacity(0.55))

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(projectFiles, id: \.self) { f in
                        let isSel = selectedFilePath == f
                        Button(action: { openFile(f) }) {
                            HStack(spacing: 7.z) {
                                ClaudeSymbol("doc.text", px: 12)
                                    .font(.claude(.caption))
                                    .foregroundStyle(isSel ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
                                Text(f)
                                    .font(.claude(.code, mono: true))
                                    .foregroundStyle(isSel ? ClaudeTheme.textPrimary : ClaudeTheme.textBody)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                            }
                            .padding(.horizontal, 10.z)
                            .padding(.vertical, 5.5.z)
                            .background(isSel ? ClaudeTheme.bgHover : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.claudeGhost)
                    }
                }
                .padding(.vertical, 4.z)
            }
        }
    }

    // MARK: - Background Tasks

    private var tasksView: some View {
        BackgroundTasksPanel(store: state.bgTasks, sessionId: tab.sessionId)
    }

    // MARK: - Embedded Browser / Artifact Preview

    private var browserView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8.z) {
                TextField("http://localhost:3000", text: $browserUrl)
                    .textFieldStyle(.plain)
                    .font(.claude(.code, mono: true))
                    .padding(.horizontal, 10.z)
                    .padding(.vertical, 6.z)
                    .background(ClaudeTheme.bgSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 7.z))

                Button(action: {
                    if let url = URL(string: browserUrl) {
                        NSWorkspace.shared.open(url)
                    }
                }) {
                    ClaudeSymbol("arrow.up.right.square", px: 16)
                        .font(.claude(.body))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .frame(width: 26.z, height: 26.z)
                }
                .buttonStyle(.claudeGhost)
                .claudeTooltip("Open in external browser")
            }
            .padding(.horizontal, 12.z)
            .padding(.vertical, 8.z)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            DrawerEmbeddedWebView(urlString: browserUrl)
        }
    }

    // MARK: - Helpers

    private func selectTool(_ tool: RightDrawerTool) {
        withAnimation(ClaudeMotion.reveal) {
            if tool != .launcher && !state.openDrawerTabs.contains(tool) {
                state.openDrawerTabs.append(tool)
            }
            state.activeDrawerTool = tool
        }
    }

    private func toolTitle(_ tool: RightDrawerTool) -> String {
        switch tool {
        case .launcher: return "Tools"
        case .changes: return "Changes"
        case .files: return "Files"
        case .terminal: return "Terminal"
        case .tasks: return "Tasks"
        case .browser: return "Browser"
        }
    }

    private func toolIcon(_ tool: RightDrawerTool) -> String {
        switch tool {
        case .launcher: return "square.grid.2x2"
        case .changes: return "plus.forwardslash.minus"
        case .files: return "folder"
        case .terminal: return "terminal"
        case .tasks: return "diamond"
        case .browser: return "globe"
        }
    }

    private func loadDataForTool(_ tool: RightDrawerTool) {
        switch tool {
        case .changes: loadGitDiff()
        case .files: loadFiles(query: fileFilter)
        case .tasks: Task { await state.refreshSessionsList() }
        default: break
        }
    }

    private func loadGitDiff() {
        loadingDiff = true
        Task {
            let res = try? await state.client.request(["op": "git_diff", "cwd": tab.cwd], as: GitDiffResponse.self)
            gitDiff = res
            loadingDiff = false
        }
    }

    private func loadFiles(query: String) {
        struct FilesResp: Decodable { let files: [String] }
        Task {
            if let res = try? await state.client.request(["op": "list_files", "cwd": tab.cwd, "query": query], as: FilesResp.self) {
                projectFiles = res.files
            }
        }
    }

    private func openFile(_ relPath: String) {
        selectedFilePath = relPath
        selectedFileContent = "Loading…"
        Task {
            if let res = try? await state.client.request(["op": "read_file", "cwd": tab.cwd, "path": relPath], as: FileReadResponse.self) {
                selectedFileContent = res.error ?? res.content
            } else {
                selectedFileContent = "Failed to read file."
            }
        }
    }

    private func diffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return ClaudeTheme.success }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return ClaudeTheme.danger }
        if line.hasPrefix("@@") { return ClaudeTheme.planAccent }
        return ClaudeTheme.textBody
    }

    private func diffLineBg(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color(nsColor: ClaudeTheme.diffAddBgNS) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color(nsColor: ClaudeTheme.diffDelBgNS) }
        return .clear
    }
}

private struct DrawerLauncherButton: View {
    let icon: String
    let title: String
    let shortcut: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12.z) {
                ClaudeSymbol(icon, px: 16)
                    .font(.claude(.body))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(width: 20.z)
                Text(title)
                    .font(.claude(.body, weight: .regular))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                if !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.7))
                }
            }
            .padding(.horizontal, 12.z)
            .padding(.vertical, 9.z)
            .background(
                RoundedRectangle(cornerRadius: 8.z)
                    .fill(hovering ? ClaudeTheme.bgHover.opacity(0.75) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
        .claudeOnHover { hovering = $0 }
    }
}

private struct DrawerEmbeddedWebView: NSViewRepresentable {
    let urlString: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(context.coordinator.files, forURLScheme: LocalFileSchemeHandler.scheme)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        load(urlString, into: wv, coord: context.coordinator)
        return wv
    }

    func updateNSView(_ wv: WKWebView, context: Context) {
        if context.coordinator.lastLoaded != urlString {
            load(urlString, into: wv, coord: context.coordinator)
        }
    }

    private func load(_ raw: String, into wv: WKWebView, coord: Coordinator) {
        coord.lastLoaded = raw
        guard let url = URL(string: raw) else { return }
        if url.isFileURL {
            // Local files go through LocalFileSchemeHandler so text is decoded the way
            // Chromium (Claude.app) decodes it; see the handler for why.
            coord.files.root = url.deletingLastPathComponent().standardizedFileURL
            wv.load(URLRequest(url: LocalFileSchemeHandler.url(for: url)))
        } else {
            wv.load(URLRequest(url: url))
        }
    }

    @MainActor
    final class Coordinator {
        var lastLoaded: String = ""
        let files = LocalFileSchemeHandler()
    }
}

/// Serves local files to the drawer browser with a correct text encoding.
///
/// Problem: a local HTML page without a `<meta charset>` showed mojibake ("Ð½Ð°" instead of
/// Cyrillic). WebKit decodes `file://` text with no declared charset as Windows-1252, while
/// Claude.app's Chromium detects the encoding from the bytes and shows UTF-8 correctly. The
/// same happens to CSS, JS, JSON or SVG files the page loads.
///
/// Fix: files are served through this scheme handler. Every text resource whose bytes are
/// valid UTF-8 (or start with a UTF-8 BOM) is declared `charset=utf-8`; anything else is
/// passed without a charset, so a page's own declaration or WebKit's sniffing still applies.
/// Valid UTF-8 that is really another encoding is practically impossible for non-ASCII text,
/// and pure ASCII decodes the same either way. Access is limited to the opened file's folder
/// tree, like `loadFileURL(allowingReadAccessTo:)` was. Relative links, subresources and
/// fetch() keep working because every URL stays on this scheme with the real path.
@MainActor
final class LocalFileSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "claude-local"
    var root = URL(fileURLWithPath: "/")

    static func url(for file: URL) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = ""
        c.path = file.standardizedFileURL.path
        c.query = file.query
        c.fragment = file.fragment
        return c.url ?? file
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let file = URL(fileURLWithPath: url.path).standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard file.path.hasPrefix(rootPath) || file.path == root.path else {
            task.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        var isDir: ObjCBool = false
        let target = FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir) && isDir.boolValue
            ? file.appendingPathComponent("index.html") : file
        guard let data = try? Data(contentsOf: target) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = UTType(filenameExtension: target.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let isText = mime.hasPrefix("text/") || ["application/javascript", "application/json", "application/xml",
                                                  "image/svg+xml", "application/xhtml+xml"].contains(mime)
        let charset = isText && String(data: data, encoding: .utf8) != nil ? "utf-8" : nil
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: charset))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
