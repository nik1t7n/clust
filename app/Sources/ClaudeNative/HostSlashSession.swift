import AppKit
import SwiftUI

// What the host slash commands of docs/re/13-host-commands.md do. HostSlash.swift holds the table;
// each row calls one function here. Claude.app's handlers: ion `ce21b32e2` (session commands) and
// `c360a9e1c` (composer dispatch: /model, /fork, /add-dir, /resume, terminal actions).

/// A composer popup that a slash command asks for. A new `id` per request, so asking twice works.
struct ComposerRequest: Equatable {
    enum Kind { case model, effort, ring }
    let id = UUID()
    let kind: Kind
    let tabId: String
}

extension AppState {
    private func hostToast(_ text: String, error: Bool = false) {
        ToastCenter.shared.show(text, error: error)
    }

    private func ask(_ kind: ComposerRequest.Kind, tab: OpenTab) {
        HostUI.shared.composerRequest = ComposerRequest(kind: kind, tabId: tab.id)
    }

    // MARK: /model [id]

    /// No argument: the model picker. With one: the model it names, or "isn't an available model".
    func hostModel(tabIndex idx: Int, arg: String) {
        let tab = tabs[idx]
        if arg.isEmpty { ask(.model, tab: tab); return }
        if tab.status == .running || tab.status == .starting {
            hostToast("Model can\u{2019}t be changed for this session right now.", error: true)
            return
        }
        let q = arg.lowercased()
        let models = pickerModels
        func names(_ m: PickerModel) -> [String] { ([m.name, m.value, m.id] + Array(m.aliases)).map { $0.lowercased() } }
        let found = models.first { names($0).contains(q) }
            ?? { () -> PickerModel? in
                let hits = models.filter { m in names(m).contains { $0.contains(q) } }
                return hits.count == 1 ? hits[0] : nil
            }()
        guard let m = found else {
            hostToast("\u{201C}\(arg)\u{201D} isn\u{2019}t an available model.", error: true)
            return
        }
        setModelForActiveTab(m.value)
    }

    // MARK: /effort [level]

    /// No argument: the picker with the Effort flyout. A level the model offers: set at once. Anything
    /// else goes to the CLI, as Claude.app's `unhandled` does.
    func hostEffort(tabIndex idx: Int, arg: String, typed: String) {
        let tab = tabs[idx]
        guard let model = selectedPickerModel(for: tab), !model.effortLevels.isEmpty else {
            dispatchMessage(tabIndex: idx, text: typed, images: [], skipHost: true)
            return
        }
        if arg.isEmpty { ask(.effort, tab: tab); return }
        let level = arg.lowercased()
        guard model.effortLevels.contains(level) else {
            dispatchMessage(tabIndex: idx, text: typed, images: [], skipHost: true)
            return
        }
        setEffortForActiveTab(level)
    }

    // MARK: /fork [prompt]

    func hostFork(tabIndex idx: Int, arg: String) {
        guard tabs[idx].sessionId != nil else {
            hostToast("Fork isn\u{2019}t available for this session.", error: true)
            return
        }
        forkActiveSession()
        guard !arg.isEmpty, let n = activeTabIndex else { return }
        dispatchMessage(tabIndex: n, text: arg, images: [])
    }

    // MARK: /copy [N]

    /// The text of each turn's final reply, oldest first.
    static func replyTexts(of tab: OpenTab) -> [String] {
        var out: [String] = []
        var current: String?
        for m in tab.messages {
            if isUserPrompt(m) {
                if let c = current { out.append(c) }
                current = nil
                continue
            }
            guard m.role == "assistant", m.parentToolUseId == nil else { continue }
            let t = m.blocks.compactMap { b -> String? in if case .text(let s) = b { return s }; return nil }
                .joined(separator: "\n\n")
            if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { current = t }
        }
        if let c = current { out.append(c) }
        return out
    }

    func hostCopy(tabIndex idx: Int, arg: String) {
        let tab = tabs[idx]
        var n = 1
        if !arg.isEmpty {
            guard arg.allSatisfy(\.isNumber), let v = Int(arg), v >= 1 else {
                hostToast("That isn\u{2019}t a reply number. Use /copy for Claude\u{2019}s latest reply, or /copy 2 or higher for an earlier one.", error: true)
                return
            }
            n = v
        }
        if tab.status == .running || tab.status == .starting {
            hostToast("Claude is still replying. Send /copy when the reply is done.", error: true)
            return
        }
        let replies = Self.replyTexts(of: tab)
        if replies.isEmpty { hostToast("There\u{2019}s no reply to copy yet.", error: true); return }
        guard n <= replies.count else {
            hostToast(replies.count == 1
                ? "Only 1 reply is available to copy. Use /copy without a number."
                : "Only \(replies.count) replies are available to copy. Use a number up to \(replies.count).", error: true)
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(replies[replies.count - n], forType: .string)
        hostToast("Reply copied to clipboard.")
    }

    // MARK: /help

    static let supportURL = URL(string: "https://support.claude.com/articles/9015913-how-to-get-support")!

    func hostHelp() {
        // A test copy must not open the owner's browser.
        if TestHooks.enabled { hostToast("Opens \(Self.supportURL.absoluteString)"); return }
        NSWorkspace.shared.open(Self.supportURL)
    }

    func hostLogs() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude-native")
        if TestHooks.enabled { hostToast("Logs: \(dir.path)"); return }
        NSWorkspace.shared.open(dir)
    }

    // MARK: /diff, /tasks, /workflows

    /// The right drawer on `tool`: shown when it is not, as Claude.app's toggle does for the panes.
    func hostDrawer(_ tool: RightDrawerTool, onlyOpen: Bool = false) {
        if onlyOpen && showWorkspaceDrawer && activeDrawerTool == tool { return }
        toggleWorkspaceDrawer(tool: tool)
    }

    // MARK: /usage, /autocompact

    /// Claude.app opens Settings > Usage (an account page). The clone's plan windows and the context
    /// breakdown live in the composer ring card, so that is what opens.
    func hostUsage(tabIndex idx: Int) {
        refreshPlanUsage()
        refreshContextUsage(tabId: tabs[idx].id, allowProbe: true)
        ask(.ring, tab: tabs[idx])
    }

    func hostAutocompact(tabIndex idx: Int, arg: String, typed: String) {
        if tabs[idx].sessionId == nil {
            hostToast("Context settings work once this session starts. Send your first message to start it.", error: true)
            return
        }
        if arg.isEmpty { hostUsage(tabIndex: idx); return }
        dispatchMessage(tabIndex: idx, text: typed, images: [], skipHost: true)
    }

    // MARK: /theme [system|light|dark]

    func hostTheme(arg: String) {
        let word = arg.lowercased()
        let mode: AppAppearanceMode? = word == "auto" ? .system : AppAppearanceMode(rawValue: word)
        guard let mode else {
            HostUI.shared.settingsTab = .appearance
            showSettingsSheet = true
            return
        }
        appearanceMode = mode
        hostToast("Appearance set to \(mode.label)")
    }

    // MARK: /resume [search]

    func hostResume(arg: String) {
        HostUI.shared.switcherQuery = arg
        showQuickSwitcher = true
    }

    // MARK: /add-dir [path]

    /// Claude.app mounts the folder in its main process (`addFolderToSession`). The CLI has no
    /// /add-dir in this mode ("isn't available in this environment"), but it takes
    /// `permissions.additionalDirectories` through `apply_flag_settings`, which lasts for this
    /// session only and writes no settings file (probed: `get_settings` lists it afterwards).
    func hostAddDir(tabIndex idx: Int, arg: String) {
        let tab = tabs[idx]
        guard let sid = tab.sessionId, tab.status != .hibernated else {
            hostToast("Adding a folder works once this session starts. Send your first message to start it.", error: true)
            return
        }
        var path = (arg as NSString).expandingTildeInPath
        if arg.isEmpty {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.message = "Select a folder to give Claude access to"
            panel.prompt = "Add folder"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            path = url.path
        }
        path = URL(fileURLWithPath: path).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            hostToast("\u{201C}\(arg.isEmpty ? path : arg)\u{201D} isn\u{2019}t a folder.", error: true)
            return
        }
        let cwd = tab.cwd
        Task {
            let cur = await cliTry(.getSettings, session: sid, cwd: cwd)
            let have = (cur?["effective"]?["permissions"]?["additionalDirectories"]?.asArray ?? []).compactMap(\.stringValue)
            if path == cwd || have.contains(path) {
                ToastCenter.shared.show("\(URL(fileURLWithPath: path).lastPathComponent) is already part of this session.")
                return
            }
            let ok = await cliTry(.applyFlagSettings, session: sid, cwd: cwd,
                                  body: ["settings": ["permissions": ["additionalDirectories": have + [path]]]]) != nil
            ToastCenter.shared.show(ok ? "Added \(URL(fileURLWithPath: path).lastPathComponent) to this session."
                                       : "Adding a folder isn\u{2019}t available for this session.", error: !ok)
        }
    }

    // MARK: /output-style [style]

    /// The styles the CLI offers for this folder and the one in effect for this session.
    func outputStyles(for tab: OpenTab) async -> (styles: [String], current: String) {
        async let list = cliTry(.reloadOutputStyles, session: nil, cwd: tab.cwd)
        async let settings = cliTry(.getSettings, session: tab.sessionId, cwd: tab.cwd)
        let (l, s) = await (list, settings)
        let styles = (l?["available_output_styles"]?.asArray ?? []).compactMap(\.stringValue)
        return (styles, s?["effective"]?["outputStyle"]?.stringValue ?? "default")
    }

    /// Sets the style for this session only (`apply_flag_settings`, the way Claude.app does; the
    /// user's settings file is not touched). clauded remembers it for the session and passes it
    /// when the session's process starts again, so it survives closing the tab or a restart.
    func applyOutputStyle(tabId: String, style: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }), let sid = tabs[idx].sessionId,
              tabs[idx].status != .hibernated else { return }
        nonisolated(unsafe) let req: [String: Any] = ["op": "set_session_settings", "session_id": sid, "output_style": style]
        Task {
            do {
                _ = try await client.request(req, as: JSONValue.self, timeoutSeconds: 45)
                ToastCenter.shared.show("Output style set to \(style).")
            } catch {
                ToastCenter.shared.show("Couldn\u{2019}t set the output style.", error: true)
            }
        }
    }

    func hostOutputStyle(tabIndex idx: Int, arg: String) {
        let tab = tabs[idx]
        guard tab.sessionId != nil, tab.status != .hibernated else {
            hostToast("Output styles work once this session starts. Send your first message to start it.", error: true)
            return
        }
        if arg.isEmpty { HostUI.shared.dialog = .outputStyle(tabId: tab.id); return }
        Task {
            let (styles, current) = await outputStyles(for: tab)
            let q = arg.lowercased()
            guard let hit = styles.first(where: { $0.lowercased() == q }) else {
                hostToast("\u{201C}\(arg)\u{201D} isn\u{2019}t an available output style.", error: true)
                return
            }
            if hit == current { hostToast("Output style already set to \(hit).") } else { applyOutputStyle(tabId: tab.id, style: hit) }
        }
    }

    // MARK: /advisor [model]

    func hostAdvisor(tabIndex idx: Int, arg: String, typed: String) {
        if arg.isEmpty { HostUI.shared.dialog = .advisor(tabId: tabs[idx].id); return }
        dispatchMessage(tabIndex: idx, text: typed, images: [], skipHost: true)
    }
}

// MARK: Dialogs

/// `/advisor`: "Let Claude consult a stronger model at key moments." One choice, Apply sends
/// `/advisor <choice>` to the CLI (ion `ce21b32e2`, `Si`).
struct AdvisorDialogView: View {
    @Environment(AppState.self) var state
    @Environment(\.dismiss) private var dismiss
    let tabId: String
    static let choices = ["fable", "opus", "sonnet", "off"]
    @State private var choice: String?

    var body: some View {
        HostDialogShell(title: "Advisor", width: 420.z, height: 230.z) {
            VStack(alignment: .leading, spacing: 14.z) {
                Text("Let Claude consult a stronger model at key moments.")
                    .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                Picker("Advisor model", selection: $choice) {
                    Text("Choose a model").tag(String?.none)
                    ForEach(Self.choices, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                .labelsHidden()
                Spacer(minLength: 0)
                HStack {
                    Spacer()
                    Button("Apply") { apply() }
                        .buttonStyle(.borderedProminent)
                        .disabled(choice == nil)
                }
            }
            .padding(.horizontal, 24.z).padding(.bottom, 18.z)
        }
        .task {
            guard let tab = state.tabs.first(where: { $0.id == tabId }),
                  let v = await state.cliTry(.getSettings, session: tab.sessionId, cwd: tab.cwd),
                  let cur = v["effective"]?["advisorModel"]?.stringValue, Self.choices.contains(cur) else { return }
            choice = cur
        }
    }

    private func apply() {
        guard let choice, let idx = state.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        dismiss()
        state.dispatchMessage(tabIndex: idx, text: "/advisor \(choice)", images: [], skipHost: true)
    }
}

/// `/output-style`: the styles the CLI lists, the one in effect ticked; a click applies it to this session.
struct OutputStyleDialogView: View {
    @Environment(AppState.self) var state
    @Environment(\.dismiss) private var dismiss
    let tabId: String
    @State private var styles: [String] = []
    @State private var current = "default"
    @State private var loaded = false

    var body: some View {
        HostDialogShell(title: "Output style", width: 380.z, height: 320.z) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2.z) {
                    ForEach(styles, id: \.self) { s in
                        Button { pick(s) } label: {
                            HStack {
                                Text(s).font(.claude(.body)).foregroundStyle(ClaudeTheme.textPrimary)
                                Spacer()
                                if s == current {
                                    ClaudeIcon(glyph: .check, px: 16, fallback: "checkmark").foregroundStyle(ClaudeTheme.themeAccentText)
                                }
                            }
                            .padding(.horizontal, 10.z).padding(.vertical, 7.z)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.claudeGhost)
                    }
                    if loaded && styles.isEmpty {
                        Text("No output styles").font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary).padding(10.z)
                    }
                }
                .padding(.horizontal, 14.z).padding(.bottom, 14.z)
            }
        }
        .task {
            guard let tab = state.tabs.first(where: { $0.id == tabId }) else { return }
            (styles, current) = await state.outputStyles(for: tab)
            loaded = true
        }
    }

    private func pick(_ s: String) {
        dismiss()
        if s == current { ToastCenter.shared.show("Output style already set to \(s).") }
        else { state.applyOutputStyle(tabId: tabId, style: s) }
    }
}
