import AppKit
import SwiftUI

/// 1:1 Claude.app Settings Modal (⌘,) matching settings_appearance, settings_main, settings_desktop_app.
struct SettingsModalView: View {
    @Environment(AppState.self) var state
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: SettingsTab = HostUI.shared.settingsTab
    @AppStorage(TranscriptWidth.defaultsKey, store: Prefs.store) private var transcriptWidthChoice = TranscriptWidth.narrow.rawValue

    enum SettingsTab: String, CaseIterable, Identifiable {
        case appearance = "Appearance"
        case code = "Code"
        case desktop = "Desktop app"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .appearance: return "paintpalette"
            case .code: return "chevron.left.forwardslash.chevron.right"
            case .desktop: return "desktopcomputer"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings")
                    .font(.claude(.heading, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Button(action: { dismiss() }) {
                    ClaudeSymbol("xmark", px: 14)
                        .font(.claude(.footnote, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .frame(width: 26.z, height: 26.z)
                }
                .buttonStyle(.claudeGhost)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 18.z)
            .padding(.vertical, 13.z)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            HStack(spacing: 0) {
                // Left navigation rail
                VStack(alignment: .leading, spacing: 3.z) {
                    ForEach(SettingsTab.allCases) { tab in
                        Button(action: { selectedTab = tab }) {
                            HStack(spacing: 9.z) {
                                ClaudeSymbol(tab.icon, px: 14)
                                    .font(.claude(.footnote))
                                    .frame(width: 18.z)
                                Text(tab.rawValue)
                                    .font(.claude(.body, weight: selectedTab == tab ? .medium : .regular))
                                Spacer()
                            }
                            .foregroundStyle(selectedTab == tab ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                            .padding(.horizontal, 10.z)
                            .padding(.vertical, 7.z)
                            .background(
                                RoundedRectangle(cornerRadius: 7.z)
                                    .fill(selectedTab == tab ? ClaudeTheme.bgHover : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.claudeGhost)
                    }
                    Spacer()
                }
                .padding(10.z)
                .frame(width: 176.z)
                .background(ClaudeTheme.bgSidebar)

                Rectangle().fill(ClaudeTheme.borderSubtle).frame(width: 1)

                // Right settings body
                ScrollView {
                    VStack(alignment: .leading, spacing: 20.z) {
                        switch selectedTab {
                        case .appearance:
                            appearancePane
                        case .code:
                            codePane
                        case .desktop:
                            desktopPane
                        }
                    }
                    .padding(22.z)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(ClaudeTheme.bgCanvas)
        .frame(width: 680.z, height: 470.z)
    }

    private var appearancePane: some View {
        VStack(alignment: .leading, spacing: 18.z) {
            Text("Appearance")
                .font(.claude(.prose, weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)

            HStack {
                VStack(alignment: .leading, spacing: 2.z) {
                    Text("Theme")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Follows macOS appearance or stays fixed in light or dark mode")
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                HStack(spacing: 3.z) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Button(action: { state.appearanceMode = mode }) {
                            ClaudeSymbol(mode.icon, px: 16)
                                .font(.claude(.body))
                                .foregroundStyle(state.appearanceMode == mode ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                .frame(width: 34.z, height: 28.z)
                                .background(
                                    RoundedRectangle(cornerRadius: 6.z)
                                        .fill(state.appearanceMode == mode ? ClaudeTheme.bgSurface : Color.clear)
                                )
                        }
                        .buttonStyle(.claudeGhost)
                        .claudeTooltip(mode.label)
                    }
                }
                .padding(3.z)
                .background(ClaudeTheme.bgHover)
                .clipShape(RoundedRectangle(cornerRadius: 8.z))
            }
        }
    }

    private var codePane: some View {
        VStack(alignment: .leading, spacing: 18.z) {
            Text("Code")
                .font(.claude(.prose, weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)

            HStack {
                VStack(alignment: .leading, spacing: 2.z) {
                    Text("Default transcript view")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Choose how tool calls and thinking steps appear in conversations")
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                HStack(spacing: 3.z) {
                    ForEach(TranscriptViewMode.allCases) { mode in
                        Button(action: { state.transcriptViewMode = mode }) {
                            Text(mode.rawValue)
                                .lineLimit(1)
                                .font(.claude(.footnote, weight: state.transcriptViewMode == mode ? .medium : .regular))
                                .foregroundStyle(state.transcriptViewMode == mode ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                .padding(.horizontal, 10.z)
                                .padding(.vertical, 5.z)
                                .background(
                                    RoundedRectangle(cornerRadius: 6.z)
                                        .fill(state.transcriptViewMode == mode ? ClaudeTheme.bgSurface : Color.clear)
                                )
                        }
                        .buttonStyle(.claudeGhost)
                    }
                }
                .padding(3.z)
                .background(ClaudeTheme.bgHover)
                .clipShape(RoundedRectangle(cornerRadius: 8.z))
                // The control keeps its natural width; the description beside it wraps instead
                // (the labels used to break mid-word: "Norm al").
                .fixedSize()
            }

            Divider()

            HStack {
                Text("Transcript width")
                    .font(.claude(.body, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                HStack(spacing: 3.z) {
                    ForEach(TranscriptWidth.allCases) { w in
                        Button(action: { Prefs.store.set(w.rawValue, forKey: TranscriptWidth.defaultsKey) }) {
                            Text(w.label)
                                .font(.claude(.footnote, weight: transcriptWidthChoice == w.rawValue ? .medium : .regular))
                                .foregroundStyle(transcriptWidthChoice == w.rawValue ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                .padding(.horizontal, 10.z)
                                .padding(.vertical, 5.z)
                                .background(RoundedRectangle(cornerRadius: 6.z).fill(transcriptWidthChoice == w.rawValue ? ClaudeTheme.bgSurface : Color.clear))
                        }
                        .buttonStyle(.claudeGhost)
                    }
                }
                .padding(3.z)
                .background(ClaudeTheme.bgHover)
                .clipShape(RoundedRectangle(cornerRadius: 8.z))
                .fixedSize()
            }

            Divider()

            OutputStyleRow()

            Divider()

            LocalSandboxRow()

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 2.z) {
                    Text("settings.json")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Open ~/.claude/settings.json directly in your editor")
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                Button("Open") {
                    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.bordered)
            }

            if let info = state.daemonInfo {
                Divider()
                VStack(alignment: .leading, spacing: 6.z) {
                    Text("Claude CLI Runtime")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Version \(info.claudeVersion ?? "unknown") · \(info.models.count) models · \(info.commands.count) skills loaded")
                        .font(.claude(.code, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
            }
        }
    }

    private var desktopPane: some View {
        VStack(alignment: .leading, spacing: 18.z) {
            Text("Desktop app")
                .font(.claude(.prose, weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)

            HStack {
                VStack(alignment: .leading, spacing: 2.z) {
                    Text("Keep computer awake")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Prevent idle sleep while long-running agent sessions work in the background")
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                Toggle("", isOn: state.binding(\.keepComputerAwake))
                    .toggleStyle(.claude)
                    .labelsHidden()
            }

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 2.z) {
                    Text("Session daemon (clauded)")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    let workers = state.daemonInfo?.activeWorkers ?? 0
                    Text(state.isConnected ? "Connected · \(workers) warm worker(s) · hibernated tabs use 0 MB" : "Disconnected")
                        .font(.claude(.footnote))
                        .foregroundStyle(state.isConnected ? ClaudeTheme.textSecondary : ClaudeTheme.danger)
                }
                Spacer()
                if state.isConnected {
                    Button("Sleep Idle") {
                        state.hibernateAllIdleWorkers()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Reconnect") {
                        Task { await state.connect() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

/// 1:1 Claude.app Keyboard Shortcuts Modal (⌘/) matching keyboard_shortcuts_1512x949_dark.png.
struct KeyboardShortcutsModalView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    private let shortcuts: [(section: String, title: String, keys: String)] = [
        ("Navigation", "Quick Switcher", "⌘ K"),
        ("Navigation", "New Session", "⌘ N"),
        ("Navigation", "New Tab", "⌘ T"),
        ("Navigation", "Open Folder", "⌘ O"),
        ("Navigation", "Close Tab", "⌘ W"),
        ("Navigation", "Switch to Tab 1..9", "⌘ 1–9"),
        ("Navigation", "Navigate Back / Forward", "⌘ [ / ⌘ ]"),
        ("Panels", "Toggle Sidebar", "⌘ B"),
        ("Panels", "Toggle Environment & Context", "⇧ ⌘ I"),
        ("Panels", "Changes (Git Diff)", "⇧ ⌘ D"),
        ("Panels", "Files Browser", "⇧ ⌘ F"),
        ("Panels", "Browser Panel", "⇧ ⌘ B"),
        ("Panels", "Terminal", "⌘ J"),
        ("Panels", "Side Chat (Fork Session)", "⌘ ;"),
        ("Session", "Stop Generating", "Esc"),
        ("Session", "Steer Running Turn Now", "⌘ ↵"),
        ("Session", "Start Voice Dictation", "⌘ D"),
        ("Session", "Hibernate Active Worker (0 MB)", "⌥ ⌘ H"),
        ("Session", "Refresh Sessions", "⌘ R"),
        ("View", "Zoom In", "⌃ + / ⌘ +"),
        ("View", "Zoom Out", "⌃ - / ⌘ -"),
        ("View", "Reset Zoom (100%)", "⌃ 0 / ⌘ 0"),
        ("App", "Settings", "⌘ ,"),
        ("App", "Keyboard Shortcuts", "⌘ /")
    ]

    private var filtered: [(section: String, title: String, keys: String)] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return shortcuts }
        return shortcuts.filter {
            $0.title.lowercased().contains(q) || $0.section.lowercased().contains(q) || $0.keys.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyboard shortcuts")
                    .font(.claude(.heading, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Button(action: { dismiss() }) {
                    ClaudeSymbol("xmark", px: 14)
                        .font(.claude(.footnote, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .frame(width: 26.z, height: 26.z)
                }
                .buttonStyle(.claudeGhost)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 18.z)
            .padding(.vertical, 13.z)

            HStack(spacing: 8.z) {
                ClaudeSymbol("magnifyingglass", px: 14)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                TextField("Search shortcuts…", text: $filter)
                    .textFieldStyle(.plain)
                    .font(.claude(.body))
            }
            .padding(.horizontal, 12.z)
            .padding(.vertical, 8.z)
            .background(ClaudeTheme.bgHover)
            .clipShape(RoundedRectangle(cornerRadius: 8.z))
            .padding(.horizontal, 16.z)
            .padding(.bottom, 12.z)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2.z) {
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, item in
                        HStack {
                            Text(item.title)
                                .font(.claude(.body))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                            Spacer()
                            Text(item.keys)
                                .font(.claude(.caption, weight: .medium, mono: true))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                                .padding(.horizontal, 8.z)
                                .padding(.vertical, 3.z)
                                .background(ClaudeTheme.bgHover)
                                .clipShape(RoundedRectangle(cornerRadius: 5.z))
                        }
                        .padding(.horizontal, 18.z)
                        .padding(.vertical, 7.z)
                    }
                }
                .padding(.vertical, 8.z)
            }
        }
        .background(ClaudeTheme.bgCanvas)
        .frame(width: 520.z, height: 480.z)
    }
}

/// 1:1 Claude.app Memory Modal (states/memory_modal_1512x949_dark.png) opened from Environment -> Memory.
struct MemoryModalView: View {
    @Environment(AppState.self) var state
    @Environment(\.dismiss) private var dismiss
    let tab: OpenTab

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8.z) {
                    ClaudeSymbol("brain", px: 16)
                        .foregroundStyle(ClaudeTheme.accent)
                    Text("Project Memory")
                        .font(.claude(.heading, weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                }
                Spacer()
                if let path = tab.envInfo?.memoryPath {
                    Button("Open in Editor") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button(action: { dismiss() }) {
                    ClaudeSymbol("xmark", px: 14)
                        .font(.claude(.footnote, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .frame(width: 26.z, height: 26.z)
                }
                .buttonStyle(.claudeGhost)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 18.z)
            .padding(.vertical, 13.z)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            if let path = tab.envInfo?.memoryPath,
               let content = try? String(contentsOfFile: path, encoding: .utf8),
               !content.isEmpty {
                ScrollView {
                    Text(content)
                        .font(.claude(.code, mono: true))
                        .foregroundStyle(ClaudeTheme.textBody)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18.z)
                }
            } else {
                VStack(spacing: 10.z) {
                    ClaudeSymbol("brain", px: 24)
                        .font(.claude(.display, weight: .light))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Text("No MEMORY.md found for this project yet")
                        .font(.claude(.body))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(ClaudeTheme.bgCanvas)
        .frame(width: 640.z, height: 460.z)
    }
}
