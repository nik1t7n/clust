import AppKit
import SwiftUI

// /memory. Claude.app's dialog (ion chunk c33497182, `EpitaxyMemoryDialogHost`) lists the
// instruction files of the session and edits the selected one in place in its file pane (dirty
// tracking, "Discard unsaved changes?" before leaving, "Create file" for a file that does not
// exist yet) and also offers "Open in {editor}" and "Open in files pane". Files it cannot edit
// are "view only" (managed by the organisation, outside the session's folder). Notes and
// sources: docs/re/11-settings-dialogs.md.

struct MemoryItem: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String?
    let path: String?
    var exists: Bool
    /// `kind` of the CLI answer (`user`, `project`, `local`, `nested`, `managed`...); empty for
    /// the memories Claude saved.
    let kind: String
    let saved: Bool
}

/// Reads and writes of the files /memory edits. Only the file the user picked is ever written.
enum MemoryFiles {
    /// In a test copy only paths that really live under /private/tmp may be written: the copy sees
    /// the owner's sessions, and their CLAUDE.md files must stay untouched.
    static func mayWrite(_ path: String) -> Bool {
        guard TestHooks.enabled else { return true }
        return real(path).hasPrefix("/private/tmp/")
    }

    /// The path with symlinks resolved; for a file that does not exist yet its folder is resolved.
    /// `realpath(3)`, not `URL.resolvingSymlinksInPath`, which rewrites /private/tmp to /tmp.
    static func real(_ path: String) -> String {
        func resolve(_ p: String) -> String? {
            guard let c = realpath(p, nil) else { return nil }
            defer { free(c) }
            return String(cString: c)
        }
        if let r = resolve(path) { return r }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        return (resolve(parent) ?? parent) + "/" + url.lastPathComponent
    }

    /// Files the dialog may edit in place: inside the session's folder, or Claude Code's own
    /// folder in the home directory (the user's CLAUDE.md), and not managed by an organisation.
    static func isEditable(_ item: MemoryItem, cwd: String) -> Bool {
        guard !item.saved, item.kind != "managed", let p = item.path, mayWrite(p) else { return false }
        let r = real(p)
        let folder = real(cwd) + "/"
        let userDir = real(NSHomeDirectory() + "/.claude") + "/"
        return r.hasPrefix(folder) || r.hasPrefix(userDir)
    }

    static func read(_ path: String) -> String? {
        try? String(contentsOfFile: real(path), encoding: .utf8)
    }

    /// Writes `text` through a temporary file beside the target (the way editors do), keeping the
    /// target's permissions, and following a symlink to its real file.
    static func save(_ text: String, to path: String) throws {
        let target = real(path)
        guard mayWrite(target) else { throw CLIError(message: "sandbox: test copies write only under /private/tmp") }
        let fm = FileManager.default
        let perms = (try? fm.attributesOfItem(atPath: target))?[.posixPermissions]
        try text.write(toFile: target, atomically: true, encoding: .utf8)
        if let perms { try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: target) }
    }

    /// An empty file, with its folder, for a memory file that is "not created yet".
    static func create(_ path: String) throws {
        let target = real(path)
        guard mayWrite(target) else { throw CLIError(message: "sandbox: test copies write only under /private/tmp") }
        let url = URL(fileURLWithPath: target)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: target) else { return }
        try Data().write(to: url, options: .withoutOverwriting)
    }

    /// Name of the app that opens the file, for "Open in {editor}".
    static func editorName(for path: String) -> String? {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: URL(fileURLWithPath: path)) else { return nil }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }
}

struct MemoryDialogView: View {
    @Environment(AppState.self) var state
    let tabId: String
    @State private var files: [MemoryItem] = []
    @State private var saved: [MemoryItem] = []
    @State private var autoOn: Bool?
    @State private var loaded = false
    @State private var failed = false
    @State private var selected: String?
    /// The file text as on disk; nil when it cannot be read or does not exist.
    @State private var original: String?
    @State private var draft = ""
    @State private var notice: String?
    @State private var failure: String?
    @State private var pending: Leave?
    @Environment(\.dismiss) private var dismiss

    enum Leave: Equatable { case select(String), close }

    private var tab: OpenTab? { state.tabs.first { $0.id == tabId } }
    private var all: [MemoryItem] { files + saved }
    private var current: MemoryItem? { all.first { $0.id == selected } }
    private var dirty: Bool { original != nil && draft != original }
    private var editable: Bool { current.map { MemoryFiles.isEditable($0, cwd: tab?.cwd ?? "") } ?? false }

    var body: some View {
        HostDialogShell(title: "Memory", width: 960.z, height: 540.z, beforeClose: requestClose) {
            if !loaded {
                Text(failed ? "Couldn\u{2019}t load this session\u{2019}s memory files." : "Loading memory files\u{2026}")
                    .font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 24.z)
                Spacer()
            } else {
                HStack(alignment: .top, spacing: 16.z) {
                    list.frame(width: 300.z)
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 16.z)
                if let autoOn {
                    HStack(spacing: 0) {
                        Text(autoOn ? "Auto memory is on. " : "Auto memory is off. ")
                        Button("Change in Settings") {
                            HostUI.shared.dialog = nil
                            HostUI.shared.settingsTab = .code
                            state.showSettingsSheet = true
                        }.buttonStyle(.plain).underline()
                    }
                    .font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 24.z).padding(.vertical, 14.z)
                }
            }
        }
        .interactiveDismissDisabled(dirty)
        .alert("Discard unsaved changes?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard", role: .destructive) {
                let p = pending
                original = draft   // clears the dirty mark
                if case .select(let id)? = p { choose(id) } else if p == .close { dismiss() }
            }
        } message: {
            Text("Your edits to \(current?.title ?? "this file") haven\u{2019}t been saved. Leaving now discards them.")
        }
        .task { await load() }
    }

    // MARK: list

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2.z) {
                if !files.isEmpty { header("Memory files") }
                ForEach(files) { row($0) }
                if !saved.isEmpty { header("Saved by Claude").padding(.top, files.isEmpty ? 0 : 10.z) }
                ForEach(saved) { row($0) }
                if files.isEmpty && saved.isEmpty {
                    Text("No memory files yet.").font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(10.z)
                }
            }
        }
    }

    private func header(_ s: String) -> some View {
        Text(s).font(.claude(.footnote, weight: .medium)).foregroundStyle(ClaudeTheme.textMuted)
            .padding(.horizontal, 10.z).padding(.vertical, 4.z)
    }

    private func row(_ it: MemoryItem) -> some View {
        MemoryRow(item: it, selected: selected == it.id, edited: selected == it.id && dirty) { request(it.id) }
    }

    // MARK: detail

    @ViewBuilder private var detail: some View {
        if let it = current {
            VStack(alignment: .leading, spacing: 8.z) {
                detailHeader(it)
                body(of: it)
                if let failure {
                    Text(failure).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.danger)
                }
            }
            .padding(.bottom, 8.z)
        } else {
            Color.clear
        }
    }

    private func detailHeader(_ it: MemoryItem) -> some View {
        HStack(spacing: 8.z) {
            VStack(alignment: .leading, spacing: 1.z) {
                Text(it.title).font(.claude(.body, weight: .medium)).foregroundStyle(ClaudeTheme.textPrimary).lineLimit(1)
                if let d = it.detail, !d.isEmpty {
                    Text(d).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textMuted).lineLimit(1)
                }
            }
            if it.exists && !editable {
                Text(it.kind == "managed" ? "Managed by your organization" : "view only")
                    .font(.claude(.caption)).foregroundStyle(ClaudeTheme.textMuted)
            }
            Spacer(minLength: 8.z)
            if let p = it.path, it.exists {
                if let rel = relativeToFolder(p) {
                    Button("Open in files pane") { requestThen { state.openFileInDrawer(rel); HostUI.shared.dialog = nil } }
                        .buttonStyle(ClaudeButtonStyle(primary: false))
                }
                Button("Open in \(MemoryFiles.editorName(for: p) ?? "editor")") {
                    requestThen { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
                }
                .buttonStyle(ClaudeButtonStyle(primary: false))
            }
        }
        .frame(minHeight: DT.L.cdsHControl)
    }

    @ViewBuilder private func body(of it: MemoryItem) -> some View {
        if !it.exists {
            VStack(alignment: .leading, spacing: 10.z) {
                Text("not created yet").font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
                if editable {
                    Button("Create file") { create(it) }.buttonStyle(ClaudeButtonStyle(primary: true))
                }
            }
            .padding(.top, 4.z)
            Spacer(minLength: 0)
        } else if original == nil {
            Text("Couldn\u{2019}t read this file.").font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
            Spacer(minLength: 0)
        } else {
            VStack(alignment: .leading, spacing: 8.z) {
                MemoryTextView(text: $draft, editable: editable)
                    .background(RoundedRectangle(cornerRadius: 8.z).fill(ClaudeTheme.bgSurface))
                    .overlay(RoundedRectangle(cornerRadius: 8.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                if editable {
                    HStack(spacing: 8.z) {
                        Button("Save") { save() }
                            .buttonStyle(ClaudeButtonStyle(primary: true)).disabled(!dirty)
                            .keyboardShortcut("s", modifiers: .command)
                        Button("Revert") { draft = original ?? ""; failure = nil }
                            .buttonStyle(ClaudeButtonStyle(primary: false)).disabled(!dirty)
                        if let notice { Text(notice).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary) }
                        Spacer()
                    }
                }
            }
        }
    }

    private func relativeToFolder(_ path: String) -> String? {
        guard let cwd = tab?.cwd else { return nil }
        let folder = MemoryFiles.real(cwd) + "/"
        let r = MemoryFiles.real(path)
        return r.hasPrefix(folder) ? String(r.dropFirst(folder.count)) : nil
    }

    // MARK: actions

    /// Leaving the dialog or the file with unsaved edits asks first.
    private func requestClose() -> Bool {
        if dirty { pending = .close; return false }
        return true
    }

    private func requestThen(_ action: () -> Void) {
        guard !dirty else { pending = .close; return }
        action()
    }

    private func request(_ id: String) {
        guard id != selected else { return }
        if dirty { pending = .select(id); return }
        choose(id)
    }

    private func choose(_ id: String) {
        selected = id
        failure = nil; notice = nil
        guard let it = current else { return }
        if it.exists, let p = it.path {
            original = MemoryFiles.read(p)
            draft = original ?? ""
        } else {
            original = nil; draft = ""
        }
    }

    private func save() {
        guard let it = current, let p = it.path else { return }
        do {
            try MemoryFiles.save(draft, to: p)
            original = draft
            failure = nil
            notice = "Saved"
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if notice == "Saved" { notice = nil }
            }
        } catch {
            failure = "Couldn\u{2019}t save \(it.title): \(error.localizedDescription)"
        }
    }

    private func create(_ it: MemoryItem) {
        guard let p = it.path else { return }
        do {
            try MemoryFiles.create(p)
            if let i = files.firstIndex(where: { $0.id == it.id }) { files[i].exists = true }
            failure = nil
            choose(it.id)
        } catch {
            failure = "Couldn\u{2019}t create \(it.title). You can select Create file again or ask Claude to create it."
        }
    }

    private func load() async {
        guard let tab else { return }
        guard let v = try? await state.cli(.getMemoryDialog, session: tab.sessionId, cwd: tab.cwd) else {
            failed = true; return
        }
        func item(_ j: JSONValue, _ i: Int, saved: Bool) -> MemoryItem {
            let path = j["path"]?.stringValue
            return MemoryItem(
                id: path ?? "\(j["label"]?.stringValue ?? j["title"]?.stringValue ?? "m")-\(i)",
                title: j["label"]?.stringValue ?? j["title"]?.stringValue ?? j["name"]?.stringValue
                    ?? (path as NSString?)?.lastPathComponent ?? "Memory",
                detail: j["description"]?.stringValue, path: path, exists: j["exists"]?.asBool ?? true,
                kind: j["kind"]?.stringValue ?? "", saved: saved)
        }
        files = (v["files"]?.asArray ?? []).enumerated().map { item($1, $0, saved: false) }
        saved = (v["memories"]?.asArray ?? []).enumerated().map { item($1, $0, saved: true) }
        autoOn = v["auto_memory"]?["enabled"]?.asBool
        loaded = true
        if let first = all.first { choose(first.id) }
    }
}

private struct MemoryRow: View {
    let item: MemoryItem
    let selected: Bool
    let edited: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8.z) {
                Text(item.title).lineLimit(1).truncationMode(.tail)
                    .font(.claude(.body)).foregroundStyle(ClaudeTheme.textPrimary)
                if edited { Circle().fill(ClaudeTheme.textMuted).frame(width: 6.z, height: 6.z) }
                Spacer(minLength: 0)
                if !item.exists {
                    Text("not created yet").font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textMuted)
                }
            }
            .padding(.horizontal, 10.z).frame(height: 32.z)
            .background(RoundedRectangle(cornerRadius: 8.z)
                .fill(selected ? ClaudeTheme.bgSelected : (hover ? ClaudeTheme.bgHover : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// The file text: a plain monospaced text view, editable or read-only.
private struct MemoryTextView: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let tv = scroll.documentView as? NSTextView else { return scroll }
        tv.delegate = context.coordinator
        tv.drawsBackground = false
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.textContainerInset = NSSize(width: 8.z, height: 8.z)
        tv.font = NSFont.monospacedSystemFont(ofSize: 12.5.z, weight: .regular)
        tv.textColor = ClaudeTheme.textBodyNS
        tv.insertionPointColor = ClaudeTheme.textBodyNS
        tv.string = text
        tv.isEditable = editable
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? NSTextView else { return }
        tv.isEditable = editable
        if tv.string != text { tv.string = text }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MemoryTextView
        init(_ p: MemoryTextView) { parent = p }
        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            if parent.text != tv.string { parent.text = tv.string }
        }
    }
}
