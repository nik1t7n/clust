import AppKit
import SwiftUI

// Views of the host commands (docs/re/11-settings-dialogs.md). Geometry from ion `c1c1ec7b9`
// (status card: `p-lg rounded-lg w-[520px]`, rows `text-footnote`, gap 1.5, groups gap-lg) and
// the Memory modal screenshot (states/memory_modal).

/// "Session info" card in the transcript.
struct HostCardView: View {
    let card: HostCard
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12.z) {
            HStack {
                Text("Session info")
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer(minLength: 0)
                IconCopyButton(label: "Copy session info", done: copied == "all") {
                    copy(report, id: "all")
                }
            }
            .frame(minHeight: 24.z)
            VStack(alignment: .leading, spacing: 16.z) {
                ForEach(card.groups) { g in
                    VStack(alignment: .leading, spacing: 6.z) {
                        Text(g.label)
                            .font(.claude(.footnote, weight: .medium))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        VStack(alignment: .leading, spacing: 6.z) {
                            ForEach(g.rows) { r in
                                HStack(alignment: .firstTextBaseline, spacing: 12.z) {
                                    Text(r.label).foregroundStyle(ClaudeTheme.textSecondary)
                                    Spacer(minLength: 0)
                                    Text(r.value)
                                        .font(r.label == "Session ID" ? .claude(.footnote, mono: true) : .claude(.footnote))
                                        .foregroundStyle(ClaudeTheme.textPrimary)
                                        .lineLimit(r.label == "Session ID" ? 1 : nil)
                                        .truncationMode(.middle)
                                        .multilineTextAlignment(.trailing)
                                    if r.copyable {
                                        IconCopyButton(label: "Copy \(r.label.lowercased())", done: copied == r.label) {
                                            copy(r.value, id: r.label)
                                        }
                                    }
                                }
                                .font(.claude(.footnote))
                            }
                        }
                    }
                }
            }
        }
        .padding(16.z)
        .frame(width: 520.z, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4.z)
    }

    private var report: String {
        card.groups.map { g in
            "\(g.label)\n" + g.rows.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func copy(_ s: String, id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        copied = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == id { copied = nil } }
    }
}

struct IconCopyButton: View {
    let label: String
    let done: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ClaudeSymbol(done ? "checkmark" : "doc.on.doc", px: 14)
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .frame(width: 24.z, height: 24.z)
                .background(RoundedRectangle(cornerRadius: 8.z).fill(hover ? ClaudeTheme.bgHover : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .claudeTooltip(done ? "Copied" : label)
        .accessibilityLabel(label)
    }
}

/// Shared shell of the host dialogs: title, close button, body.
struct HostDialogShell<Content: View>: View {
    let title: String
    let width: CGFloat
    let height: CGFloat
    /// Asked before the close button or Escape closes the dialog; false keeps it open (unsaved edits).
    var beforeClose: (() -> Bool)? = nil
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.claude(.heading)).foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Button(action: { if beforeClose?() ?? true { dismiss() } }) {
                    ClaudeSymbol("xmark", px: 14)
                        .font(.claude(.footnote, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .frame(width: 28.z, height: 28.z)
                }
                .buttonStyle(.claudeGhost)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 24.z).padding(.top, 18.z).padding(.bottom, 10.z)
            content
        }
        .background(ClaudeTheme.bgSurface)
        .frame(width: width, height: height)
    }
}

// MARK: Memory

// The /memory dialog lives in MemoryDialog.swift.

// MARK: Skills

struct SkillsDialogView: View {
    @Environment(AppState.self) var state
    let tabId: String
    @State private var skills: [JSONValue] = []
    @State private var loaded = false

    var body: some View {
        HostDialogShell(title: "Skills", width: 640.z, height: 520.z) {
            if !loaded {
                Text("Loading skills\u{2026}").font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 24.z)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2.z) {
                        ForEach(Array(skills.enumerated()), id: \.offset) { _, s in
                            VStack(alignment: .leading, spacing: 2.z) {
                                HStack {
                                    Text(s["display_name"]?.stringValue ?? s["name"]?.stringValue ?? "")
                                        .font(.claude(.body)).foregroundStyle(ClaudeTheme.textPrimary)
                                    Spacer()
                                    if let src = s["source"]?.stringValue {
                                        Text(src).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textMuted)
                                    }
                                }
                                if let d = s["description"]?.stringValue, !d.isEmpty {
                                    Text(d).lineLimit(2).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
                                }
                            }
                            .padding(.horizontal, 10.z).padding(.vertical, 6.z)
                        }
                    }
                    .padding(.horizontal, 14.z).padding(.bottom, 14.z)
                }
            }
        }
        .task {
            if let tab = state.tabs.first(where: { $0.id == tabId }),
               let v = await state.cliTry(.getSkillsDialog, session: tab.sessionId, cwd: tab.cwd) {
                skills = v["skills"]?.asArray ?? []
            }
            loaded = true
        }
    }
}

// MARK: Plan

struct PlanDialogView: View {
    @Environment(AppState.self) var state
    let tabId: String
    @State private var text = ""

    var body: some View {
        HostDialogShell(title: "Plan", width: 720.z, height: 560.z) {
            ScrollView {
                Text(text).font(.claude(.body)).foregroundStyle(ClaudeTheme.textBody).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24.z).padding(.bottom, 18.z)
            }
        }
        .task {
            if let tab = state.tabs.first(where: { $0.id == tabId }),
               let v = await state.cliTry(.getPlan, session: tab.sessionId, cwd: tab.cwd) {
                text = ["plan", "content", "text"].lazy.compactMap { v[$0]?.stringValue }.first ?? ""
            }
        }
    }
}

/// Presents the dialogs `HostUI.dialog` asks for and starts the folder watcher.
struct HostDialogsModifier: ViewModifier {
    let state: AppState
    @ObservedObject private var host = HostUI.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { host.dialog }, set: { host.dialog = $0 })) { d in
                switch d {
                case .memory(let t): MemoryDialogView(tabId: t).environment(state).tooltipRoot()
                case .skills(let t): SkillsDialogView(tabId: t).environment(state).tooltipRoot()
                case .plan(let t): PlanDialogView(tabId: t).environment(state).tooltipRoot()
                case .advisor(let t): AdvisorDialogView(tabId: t).environment(state).tooltipRoot()
                case .outputStyle(let t): OutputStyleDialogView(tabId: t).environment(state).tooltipRoot()
                }
            }
            .task { HostWatch.shared.start(state); VisibleSessions.shared.start(state) }
    }
}
