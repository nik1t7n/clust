import SwiftUI

// Rows of Settings > Claude Code that live in the CLI's settings (ion `cd19fedd2`).

/// "Output style" (`storage: claudeCodeSetting outputStyle`). Claude.app edits the user settings
/// file; here it goes through the CLI `update_settings`, whose only accepted key is `outputStyle`
/// (probed: `sandbox`, `permissions`, `model`, `hooks`... are refused). The choices come from
/// `reload_output_styles`, the current value from `get_settings`.
struct OutputStyleRow: View {
    @Environment(AppState.self) var state
    @State private var styles: [String] = []
    @State private var current = "default"
    @State private var loaded = false

    /// Tests redirect the write to the project scope of their own throw-away folder, so the
    /// owner's settings file is never touched; the app itself writes the user scope.
    private var source: String { TestHooks.enabled ? "localSettings" : "userSettings" }
    private var cwd: String { state.activeTab?.cwd ?? NSHomeDirectory() }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2.z) {
                Text("Output style").font(.claude(.body, weight: .medium)).foregroundStyle(ClaudeTheme.textPrimary)
                Text("How Claude structures its responses in Code sessions. Applies to new sessions; the session menu can override it for a single session.")
                    .font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
            }
            Spacer()
            Menu {
                ForEach(styles, id: \.self) { s in
                    Button(action: { set(s) }) {
                        if s == current { Label { Text(s) } icon: { ClaudeIcon.image(.check, px: 16) } } else { Text(s) }
                    }
                }
            } label: {
                Text(current).font(.claude(.body))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!loaded || styles.isEmpty)
        }
        .padding(.vertical, 8.z)
        .task {
            if let v = await state.cliTry(.reloadOutputStyles, session: nil, cwd: cwd) {
                styles = (v["available_output_styles"]?.asArray ?? []).compactMap(\.stringValue)
            }
            if let v = await state.cliTry(.getSettings, session: nil, cwd: cwd) {
                current = v["effective"]?["outputStyle"]?.stringValue ?? "default"
            }
            loaded = true
        }
    }

    private func set(_ style: String) {
        // Test copies see the owner's real sessions: only ever write under a throw-away folder.
        if TestHooks.enabled && !cwd.hasPrefix("/private/tmp/") { return }
        let before = current
        current = style
        Task {
            do {
                _ = try await state.cli(.updateSettings, session: nil, cwd: cwd,
                                        body: ["source": source, "settings": ["outputStyle": style]])
            } catch { current = before }
        }
    }
}

// "Local sandbox" lives in SandboxSetting.swift.
