import SwiftUI

// Settings > Claude Code > "Local sandbox" (anchor `local-sandbox`). What Claude.app does: the
// switch calls the main process `ClaudeCode.setLocalSandboxEnabled` (app chunk B4640nE0 fn `S`),
// which refuses when a managed policy fixes `sandbox.enabled` (or the CLI's `sandbox status`
// says the source is forced or policy), and otherwise patches `sandbox.enabled` in the USER
// settings file (~/.claude/settings.json, `patchUserSettings`: parse, merge, 2-space stringify).
// It is a file write, not a control request: the CLI's `update_settings` only accepts
// `outputStyle`. "Applies to new sessions." Notes: docs/re/11-settings-dialogs.md.

enum SandboxSetting {
    /// The file the switch writes. The app writes Claude.app's file, the user settings. A test
    /// copy writes only `settings.local.json` of its own throw-away folder under /private/tmp, so
    /// the owner's settings file is never touched; nil when there is no such folder.
    static func file(cwd: String) -> URL? {
        if TestHooks.enabled {
            let folder = MemoryFiles.real(cwd)
            guard folder.hasPrefix("/private/tmp/") else { return nil }
            return URL(fileURLWithPath: folder).appendingPathComponent(".claude/settings.local.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    /// Sets `sandbox.enabled` in `url` and leaves every other byte of the file as it was.
    static func write(enabled: Bool, to url: URL) throws {
        let literal = enabled ? "true" : "false"
        let target = URL(fileURLWithPath: MemoryFiles.real(url.path))
        let fm = FileManager.default
        if !fm.fileExists(atPath: target.path) {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONTextEdit.fresh(path: ["sandbox", "enabled"], literal: literal)
                .write(to: target, atomically: true, encoding: .utf8)
            return
        }
        let old = try String(contentsOf: target, encoding: .utf8)
        // Blank file: Claude Code treats it as empty, Claude.app saves nothing into it.
        guard let new = JSONTextEdit.set(old, path: ["sandbox", "enabled"], literal: literal) else {
            throw CLIError(message: "\(target.lastPathComponent) is not a valid JSON object, so it was left as it is")
        }
        guard new != old else { return }
        let perms = (try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions]
        try new.write(to: target, atomically: true, encoding: .utf8)
        if let perms { try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: target.path) }
    }
}

struct LocalSandboxRow: View {
    @Environment(AppState.self) var state
    @ObservedObject private var host = HostUI.shared
    @State private var enabled = false
    @State private var locked = false
    @State private var supported = true
    @State private var loaded = false
    @State private var busy = false
    @State private var failure: String?
    @State private var overridden = false
    @State private var flash = false

    private var cwd: String { state.activeTab?.cwd ?? NSHomeDirectory() }
    private var file: URL? { SandboxSetting.file(cwd: cwd) }
    private var canToggle: Bool { loaded && !locked && supported && !busy && file != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 4.z) {
            HStack {
                VStack(alignment: .leading, spacing: 2.z) {
                    Text("Local sandbox").font(.claude(.body, weight: .medium)).foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Runs commands from Claude Code in an isolated sandbox. Applies to new sessions.")
                        .font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { enabled }, set: { set($0) }))
                    .labelsHidden().toggleStyle(.claude)
                    .disabled(!canToggle)
                    .claudeTooltip(locked ? "Managed by your organization" : (!supported ? "Not available on this computer" : ""))
                    .accessibilityLabel("Local sandbox")
            }
            if let failure {
                Text(failure).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.danger)
            } else if overridden {
                Text("Another settings file keeps the sandbox \(enabled ? "on" : "off") for this folder.")
                    .font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
        .padding(.vertical, 8.z)
        .background(RoundedRectangle(cornerRadius: 8.z).fill(flash ? ClaudeTheme.bgSelected : .clear)
            .padding(.horizontal, -8.z))
        .task {
            await refresh()
            if host.highlightSettingsRow == "local-sandbox" {
                withAnimation(.easeOut(duration: 0.15)) { flash = true }
                host.highlightSettingsRow = nil
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                withAnimation(.easeOut(duration: 0.4)) { flash = false }
            }
        }
    }

    /// `get_sandbox_dialog`: effective state, whether a policy fixes it, whether it is supported.
    private func refresh() async {
        if let v = await state.cliTry(.getSandboxDialog, session: nil, cwd: cwd) {
            enabled = v["enabled"]?.asBool ?? false
            locked = v["locked"]?.asBool ?? false
            supported = v["supported"]?.asBool ?? true
        }
        loaded = true
    }

    private func set(_ on: Bool) {
        guard canToggle, let url = file else { return }
        busy = true; failure = nil; overridden = false
        let before = enabled
        enabled = on
        Task {
            defer { busy = false }
            do {
                try SandboxSetting.write(enabled: on, to: url)
            } catch {
                enabled = before
                failure = "Couldn\u{2019}t change the sandbox setting: \(error.localizedDescription)"
                return
            }
            // Read it back from the CLI: another scope may still decide the effective value.
            await refresh()
            overridden = enabled != on
        }
    }
}
