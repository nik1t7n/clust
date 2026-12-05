import AppKit
import SwiftUI

// MARK: - Copy button
//
// Claude.app `Kr` (ion/c7c73e786): a ghost icon button, size xs when compact, icon Copy that turns
// into Check for 1200 ms after a successful write (Warning when the write fails), tooltip
// "Copy" / the label, then "Copied". It hides at rest and reveals with its container's hover
// (`alwaysVisible` keeps it). One component for code blocks, command, output, thinking and
// message actions.

struct ClaudeCopyButton: View {
    let label: String
    var compact = true
    /// Container hover; the button is hidden at rest unless it is always visible.
    var visible = true
    let text: () -> String

    @State private var copied = false
    @State private var generation = 0

    var body: some View {
        Button(action: copy) {
            ClaudeIcon(glyph: copied ? .check : .copy, px: compact ? 14 : 16, fallback: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(ClaudeIconButtonStyle(size: compact ? DT.L.cdsHControlXs : DT.L.cdsHControlSm, radius: DT.L.radiusMd))
        .claudeTooltip(copied ? "Copied" : label)
        .accessibilityLabel(copied ? "Copied" : label)
        .opacity(visible || copied ? 1 : 0)
        .animation(ClaudeMotion.fade, value: visible)
    }

    private func copy() {
        let value = text()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = true
        generation += 1
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if mine == generation { copied = false }
        }
    }
}

/// Message action bar button (fork, pin, quote): ghost icon button with a tooltip.
struct MessageActionButton: View {
    let glyph: CI
    let fallback: String
    let label: String
    var detail: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ClaudeIcon(glyph: glyph, px: 14, fallback: fallback)
        }
        .buttonStyle(ClaudeIconButtonStyle(size: DT.L.cdsHControlXs, radius: DT.L.radiusMd))
        .claudeTooltip(label, detail: detail)
        .accessibilityLabel(label)
    }
}

// MARK: - User bubble

/// Copy, Edit, Rewind and Fork under a user bubble, shown while the pointer is over the message.
/// Shared by the SwiftUI bubble and the AppKit feed's native one.
struct UserBubbleActions: View {
    let prompt: UserPrompt
    let messageId: String
    let hasImages: Bool
    let hovering: Bool
    var onFork: (() -> Void)?
    var onRewind: (() -> Void)?

    @Environment(AppState.self) private var state
    @ObservedObject private var edit = EditController.shared

    private var isEditing: Bool { !messageId.isEmpty && edit.editing?.messageId == messageId }
    private var working: Bool { state.activeTab.map { $0.status == .running || $0.status == .starting } ?? false }

    var body: some View {
        HStack(spacing: 2.z) {
            ClaudeCopyButton(label: "Copy message", visible: hovering) { prompt.plainText }
            if onRewind != nil, !messageId.isEmpty, !hasImages, !isEditing {
                MessageActionButton(glyph: .edit, fallback: "pencil", label: "Edit",
                                    detail: working ? "Edit is unavailable while Claude is working."
                                                    : "Saving sends this as your latest message and restarts from here.") {
                    guard !working, let tabId = state.activeTab?.id else { return }
                    edit.begin(tabId: tabId, messageId: messageId)
                }
                .opacity(hovering ? (working ? 0.4 : 1) : 0)
                .animation(ClaudeMotion.fade, value: hovering)
            }
            if let onRewind {
                MessageActionButton(glyph: .arrowCounterClockwise, fallback: "arrow.counterclockwise", label: "Rewind to here",
                                    detail: "Takes this message and everything after it out of the conversation.", action: onRewind)
                    .opacity(hovering ? 1 : 0)
                    .animation(ClaudeMotion.fade, value: hovering)
            }
            if let onFork {
                MessageActionButton(glyph: .gitFork, fallback: "arrow.triangle.branch", label: "Fork from here", action: onFork)
                    .opacity(hovering ? 1 : 0)
                    .animation(ClaudeMotion.fade, value: hovering)
            }
        }
        .frame(height: DT.L.cdsHControlXs)
    }
}

extension UserBubbleActions {
    /// The same actions for the AppKit feed's bubble (AppKitControls.swift): copy, edit, rewind, fork.
    @MainActor
    static func bar(prompt: UserPrompt, messageId: String, state: AppState?, onFork: (() -> Void)?, onRewind: (() -> Void)?) -> FeedBar {
        let working = { state?.activeTab.map { $0.status == .running || $0.status == .starting } ?? false }
        var items: [FeedBar.Item] = [.copy(label: "Copy message", text: { prompt.plainText })]
        if onRewind != nil, !messageId.isEmpty {
            items.append(.button(glyph: .edit, fallback: "pencil", label: "Edit",
                                 detail: { working() ? "Edit is unavailable while Claude is working."
                                                     : "Saving sends this as your latest message and restarts from here." },
                                 enabled: { !working() },
                                 run: {
                                     guard !working(), let tabId = state?.activeTab?.id else { return }
                                     EditController.shared.begin(tabId: tabId, messageId: messageId)
                                 }))
        }
        if let onRewind {
            items.append(.button(glyph: .arrowCounterClockwise, fallback: "arrow.counterclockwise", label: "Rewind to here",
                                 detail: { "Takes this message and everything after it out of the conversation." }, run: onRewind))
        }
        if let onFork {
            items.append(.button(glyph: .gitFork, fallback: "arrow.triangle.branch", label: "Fork from here", run: onFork))
        }
        return FeedBar(items: items, reveal: .user)
    }
}


struct UserBubbleView: View {
    let prompt: UserPrompt
    let images: [String]
    let isDark: Bool
    var onOpenLightbox: ((LightboxImageItem) -> Void)?
    var onFork: (() -> Void)?
    var onRewind: (() -> Void)?
    /// The transcript id of this message: what "Edit" rewinds to.
    var messageId = ""

    @Environment(AppState.self) private var state
    @ObservedObject private var edit = EditController.shared
    @State private var hovering = false

    private var isEditing: Bool { !messageId.isEmpty && edit.editing?.messageId == messageId }
    private var working: Bool { state.activeTab.map { $0.status == .running || $0.status == .starting } ?? false }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .trailing, spacing: 2.z) {
                if isEditing {
                    MessageEditorView(messageId: messageId, original: prompt.plainText)
                } else {
                    UserBubbleMeasure { bubble }
                }
                UserBubbleActions(prompt: prompt, messageId: messageId, hasImages: !images.isEmpty, hovering: hovering,
                                  onFork: onFork, onRewind: onRewind)
                .frame(height: DT.L.cdsHControlXs)
            }
        }
        .padding(.top, 12.z)
        .padding(.bottom, 2.z)
        .contentShape(Rectangle())
        .claudeOnHover { hovering = $0 }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 8.z) {
            if !images.isEmpty {
                HStack(spacing: 8.z) {
                    ForEach(Array(images.prefix(4).enumerated()), id: \.offset) { idx, b64 in
                        do {
                            LightboxThumb(open: { origin in
                                onOpenLightbox?(LightboxImageItem(
                                    id: LightboxGallery.userImageId(idx, b64),
                                    title: "Attached image \(idx + 1)",
                                    source: .base64(b64),
                                    origin: origin
                                ))
                            }) {
                                ThumbnailImage(source: .base64(b64), width: 96.z, height: 72.z)
                                    .clipShape(RoundedRectangle(cornerRadius: 8.z))
                                    .overlay(RoundedRectangle(cornerRadius: 8.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                            }
                            .buttonStyle(.claudeGhost)
                            .claudeTooltip("Click to preview image")
                        }
                    }
                }
            }
            if !prompt.attachments.isEmpty {
                VStack(alignment: .leading, spacing: 4.z) {
                    ForEach(Array(prompt.attachments.enumerated()), id: \.offset) { _, a in
                        HStack(spacing: 6.z) {
                            ClaudeIcon(glyph: .attachment, px: 12, fallback: "paperclip")
                            Text(a.label ?? a.text.components(separatedBy: "\n").first ?? "")
                                .font(.claude(.caption))
                                .lineLimit(1)
                        }
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.horizontal, DT.L.cdsPadSm)
                        .padding(.vertical, 3.z)
                        .background(RoundedRectangle(cornerRadius: DT.L.radiusSm, style: .continuous).fill(DT.C.cdsAlpha1))
                        .claudeTooltip(String(a.text.prefix(400)))
                    }
                }
            }
            ForEach(Array(prompt.parts.enumerated()), id: \.offset) { _, part in
                switch part.kind {
                case .text:
                    // Claude.app's bubble text is `text-prose font-normal` (`ion/shared-21`, UserMessage):
                    // the prose size at the regular weight, not the 520 heading weight (it read as bold).
                    Text(part.text)
                        .font(.claude(.prose))
                        .lineSpacing(ClaudeType.prose.lineSpacing)
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .textSelection(.enabled)
                case .quote:
                    HStack(alignment: .top, spacing: 8.z) {
                        RoundedRectangle(cornerRadius: 1.z).fill(DT.C.cdsAlpha3).frame(width: 2.z)
                        Text(part.text)
                            .font(.claude(.footnote))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(4)
                            .textSelection(.enabled)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .parity("feed.userBubble.content")
        .padding(.horizontal, DT.L.cdsPadLg)
        .padding(.vertical, DT.L.cdsPadMd)
        // `[data-cds=UserMessage]` (`ion/c6a992d55`): bg `--cds-bg-user-message`, radius
        // `--cds-message-bubble-radius` (= --cds-radius + .25rem = the card radius), no ring or shadow
        // unless the bubble is tinted.
        .background(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous).fill(ClaudeTheme.bgUserBubble))
        .parity("feed.userBubble", ["radius": Double(DT.L.radiusCard / UIZoom.factor)])
    }
}

/// `width: fit-content; max-width: var(--cds-message-bubble-measure)` = 85% of the column
/// (`ion/c6a992d55`), right aligned.
private struct UserBubbleMeasure: Layout {
    static let share: CGFloat = 0.85
    /// The measured size of the bubble for the width it was measured at (SwiftUI asks twice: size, then place).
    struct Memo { var width: CGFloat = -1; var size: CGSize = .zero }
    func makeCache(subviews: Subviews) -> Memo { Memo() }

    private func bubble(_ total: CGFloat, _ subviews: Subviews, _ memo: inout Memo) -> CGSize {
        if memo.width == total { return memo.size }
        let s = subviews.first?.sizeThatFits(ProposedViewSize(width: total * Self.share, height: nil)) ?? .zero
        memo = Memo(width: total, size: s)
        return s
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Memo) -> CGSize {
        let total = proposal.width ?? 10_000
        return CGSize(width: total, height: bubble(total, subviews, &cache).height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Memo) {
        guard let child = subviews.first else { return }
        let s = bubble(bounds.width, subviews, &cache)
        child.place(at: CGPoint(x: bounds.maxX - s.width, y: bounds.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(width: s.width, height: s.height))
    }
}

// MARK: - Notice row

/// A status row ("Session moved to ...", "Compacted session . saved N tokens", API retry,
/// refusal notes): a Step row without chevron, `text-body text-secondary`, the directory in the
/// mono UI font (`ion/c1c1ec7b9` `t3`, `ion/c80ec48f8` `xt`).
struct NoticeRowView: View {
    let notice: TranscriptNotice
    var isOpen = false
    var onToggle: () -> Void = {}

    var body: some View {
        if let detail = notice.detail {
            // A row with a note under it (idle compaction): the Step row's chevron opens a card
            // with the note, as Claude.app does.
            VStack(alignment: .leading, spacing: DT.L.cdsPadSm) {
                Button(action: onToggle) {
                    HStack(spacing: 6.z) {
                        Text(notice.label)
                            .font(.claude(.body))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        ClaudeIcon(glyph: isOpen ? .caretDown : .caretRight, px: 12, fallback: isOpen ? "chevron.down" : "chevron.right")
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudeBare)
                if isOpen {
                    Text(detail)
                        .font(.claude(.body))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DT.L.cdsPadMd)
                        .padding(.vertical, DT.L.cdsPadSm)
                        .overlay(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous).strokeBorder(DT.C.cdsBorder, lineWidth: 1))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, DT.L.cdsPadSm)
            .padding(.leading, 4.z)
        } else {
            plainRow
        }
    }

    private var plainRow: some View {
        HStack(spacing: 8.z) {
            (Text(notice.label)
                + (notice.mono.map { Text(" ") + Text($0).font(.claude(.body, mono: true)) } ?? Text(""))
                + (notice.trailing.map { Text(" \u{00B7} \($0)") } ?? Text("")))
                .font(.claude(.body))
                .foregroundStyle(notice.danger ? ClaudeTheme.danger : ClaudeTheme.textSecondary)
                .textSelection(.enabled)
            Spacer(minLength: 8.z)
            if let action = notice.action { RewindMarkerButton(action: action) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, DT.L.cdsPadSm)
        .padding(.leading, 4.z)
    }
}

// MARK: - Opened thought

/// A run that is one thought opens straight to its text, as Claude.app's thinking item (`Ic`)
/// is one Step whose panel is the body (`ps-[--cds-assistant-message-text-inset]`, `pt-xs`), not a
/// card with a second "Thought process" row that had to be opened again (2026-12-04).
/// ThinkingBody's copy button for the native thought (AppKitFeedProse `.thought`): shown while the
/// pointer is over the row.

struct ThoughtPanel: View {
    let text: String
    let streaming: Bool
    let isDark: Bool
    @State private var hovering = false

    var body: some View {
        ThinkingBody(text: text, streaming: streaming, isDark: isDark, hovering: hovering)
            .frame(maxWidth: .infinity, alignment: .leading)
            .claudeOnHover { hovering = $0 }
    }
}

// MARK: - Opened run of steps

/// `flex flex-col divide-y overflow-y-clip rounded-card shadow-card-ring`, cells `px-md py-sm`.
struct ToolRunCard: View {
    let steps: [ActivityStep]
    let streaming: Bool
    let isDark: Bool
    let thinkingOpenByDefault: Bool
    let openSteps: Set<String>
    let onToggleStep: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { i, step in
                if i > 0 { Rectangle().fill(DT.C.cdsBorder).frame(height: 1) }
                ToolRunCell(
                    step: step,
                    streaming: streaming,
                    isDark: isDark,
                    isOpen: isOpen(step),
                    onToggle: { onToggleStep(step.id) }
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous).strokeBorder(DT.C.cdsBorder, lineWidth: 1))
    }

    /// Thinking opens by default in the Thinking and Verbose views; a click flips either way.
    private func isOpen(_ step: ActivityStep) -> Bool {
        var byDefault = false
        if case .thinking = step.kind { byDefault = thinkingOpenByDefault }
        return byDefault != openSteps.contains(step.id)
    }
}

private struct ToolRunCell: View {
    let step: ActivityStep
    let streaming: Bool
    let isDark: Bool
    let isOpen: Bool
    let onToggle: () -> Void

    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: DT.L.cdsPadSm) {
            Button(action: onToggle) {
                HStack(spacing: 6.z) {
                    Text(label)
                        .font(.claude(.body))
                        .foregroundStyle(failed ? ClaudeTheme.danger : (hovering ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary))
                        .lineLimit(1)
                    if case .tool(let t) = step.kind, t.added > 0 || t.removed > 0 {
                        Text("+\(t.added) -\(t.removed)")
                            .font(.claude(.caption, mono: true))
                            .foregroundStyle(ClaudeTheme.success)
                    }
                    Spacer(minLength: 0)
                    ClaudeIcon(glyph: isOpen ? .caretDown : .caretRight, px: 12, fallback: isOpen ? "chevron.down" : "chevron.right")
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .opacity(hovering || isOpen ? 1 : 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.claudeBare)

            if isOpen {
                switch step.kind {
                case .thinking(let text):
                    ThinkingBody(text: text, streaming: streaming, isDark: isDark, hovering: hovering)
                case .tool(let tool):
                    ToolStepBody(tool: tool, streaming: streaming, isDark: isDark, hovering: hovering)
                }
            }
        }
        .padding(.horizontal, DT.L.cdsPadMd)
        .padding(.vertical, DT.L.cdsPadSm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .claudeOnHover { hovering = $0 }
    }

    private var failed: Bool {
        if case .tool(let t) = step.kind { return t.isError && t.category != .bash }
        return false
    }

    private var label: String {
        switch step.kind {
        case .thinking: return streaming ? "Thinking\u{2026}" : "Thought process"
        case .tool(let t): return ToolRunSummary.stepLabel(t)
        }
    }
}

// MARK: - Bodies

/// Thinking detail: markdown with inherited typography (`text-body text-secondary`), in the
/// 400 px clamp the owner chose, with "Copy as quote" (`> **Thinking** (~N tok)`).
struct ThinkingBody: View {
    let text: String
    let streaming: Bool
    let isDark: Bool
    let hovering: Bool

    var body: some View {
        HStack(alignment: .top, spacing: DT.L.cdsPadXs) {
            ClaudeClampedScroll(maxHeight: ClaudeClamp.output, stickToBottom: streaming) {
                SelectableProse(text: RenderedTextCache.shared.thinking(key: "th-\(text.hashValue)", text: text, isDark: isDark, isStreaming: streaming),
                                onSettle: { _ in })
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ClaudeCopyButton(label: "Copy as quote", visible: hovering) { Self.quote(text) }
        }
    }

    static func quote(_ text: String) -> String {
        let body = text.components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n")
        return "> **Thinking** (~\(Int((Double(text.count) / 4).rounded())) tok)\n>\n\(body)"
    }
}

/// A tool call opened inside a run (`ZS` in ion/cb6930dae): name row with the copy action,
/// the command or input, then what it printed.
struct ToolStepBody: View {
    let tool: ToolStep
    let streaming: Bool
    let isDark: Bool
    let hovering: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DT.L.cdsPadMd) {
            header
            if let o = tool.oldStr, let n = tool.newStr {
                let diff = (try? AttributedString(
                    MarkdownRenderer.renderEditDiff(oldString: String(o.prefix(20_000)), newString: String(n.prefix(20_000)), isDark: isDark),
                    including: \.appKit
                )) ?? AttributedString("\(o)\n---\n\(n)")
                ClaudeClampedScroll(maxHeight: ClaudeClamp.output) { Text(diff).textSelection(.enabled) }
            } else if tool.category == .bash {
                if !tool.detail.isEmpty {
                    ClaudeClampedScroll(maxHeight: ClaudeClamp.command) { codeText(tool.detail) }
                }
                bashOutput
            } else {
                if !tool.detail.isEmpty {
                    ClaudeClampedScroll(maxHeight: ClaudeClamp.input) { codeText(tool.detail) }
                }
                if let r = tool.result, !r.isEmpty {
                    HStack(alignment: .top, spacing: DT.L.cdsPadXs) {
                        ClaudeClampedScroll(maxHeight: ClaudeClamp.output) {
                            codeText(r).foregroundStyle(tool.isError ? ClaudeTheme.danger : ClaudeTheme.textSecondary)
                        }
                        ClaudeCopyButton(label: "Copy output", visible: hovering) { r }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(tool.category == .bash ? "Bash" : tool.name)
                .font(.claude(.body))
                .foregroundStyle(ClaudeTheme.textSecondary)
            Spacer(minLength: 0)
            if tool.category == .bash, !tool.detail.isEmpty {
                ClaudeCopyButton(label: "Copy command", visible: hovering || streaming && tool.result == nil) { Self.command(tool.detail) }
            }
        }
    }

    /// The call's `$ ` prompt prefix is display only; Copy takes the command.
    private static func command(_ detail: String) -> String {
        detail.hasPrefix("$ ") ? String(detail.dropFirst(2)) : detail
    }

    @ViewBuilder
    private var bashOutput: some View {
        if let out = BashOutput.parse(result: tool.result, isError: tool.isError) {
            HStack(alignment: .top, spacing: DT.L.cdsPadXs) {
                VStack(alignment: .leading, spacing: DT.L.cdsPadMd) {
                    if let code = out.exitCode {
                        Text("Exit code \(code)")
                            .font(.claude(.body))
                            .foregroundStyle(code != 0 ? ClaudeTheme.danger : ClaudeTheme.textMuted)
                    }
                    if out.noOutput {
                        Text("No output")
                            .font(.claude(.body))
                            .foregroundStyle(ClaudeTheme.textMuted)
                    }
                    if !out.text.isEmpty {
                        ClaudeClampedScroll(maxHeight: ClaudeClamp.output, stickToBottom: streaming) {
                            codeText(String(out.text.prefix(20_000)))
                                .foregroundStyle(tool.isError && out.exitCode == nil ? ClaudeTheme.danger : ClaudeTheme.textSecondary)
                        }
                    }
                    if out.stopped {
                        Text("Stopped")
                            .font(.claude(.body))
                            .foregroundStyle(ClaudeTheme.textMuted)
                    }
                }
                if !out.text.isEmpty {
                    ClaudeCopyButton(label: "Copy output", visible: hovering) { out.text }
                }
            }
        }
    }

    private func codeText(_ s: String) -> some View {
        Text(String(s.prefix(20_000)))
            .font(.claude(.code, mono: true))
            .lineSpacing(ClaudeType.code.lineSpacing)
            .textSelection(.enabled)
    }
}


// MARK: - Queued message

/// A message sent while Claude works (CLI `priority: later`), shown under the last bubble as Claude.app
/// does (`Re`, `ion/c81c42cdb`; receipts `dH`): the bubble, then a right-aligned row with the receipt
/// "Runs after this turn", ghost icon buttons (edit in composer, remove) and the ghost xs "Send now"
/// (shortcut cmd+enter, tooltip "Stops Claude's current step so it reads this message next.").
struct QueuedMessageRow: View {
    let tabId: String
    let message: QueuedMessage
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .trailing, spacing: 2.z) {
            UserBubbleMeasure {
                Text(message.text.isEmpty ? "Image" : message.text)
                    .font(.claude(.prose))
                    .lineSpacing(ClaudeType.heading.lineSpacing)
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .padding(.horizontal, DT.L.cdsPadLg)
                    .padding(.vertical, DT.L.cdsPadMd)
                    .background(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous).fill(ClaudeTheme.bgUserBubble))
            }
            .opacity(0.7)
            HStack(spacing: 2.z) {
                Text("Runs after this turn")
                    .font(.claude(.caption))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.trailing, DT.L.cdsPadSm)
                MessageActionButton(glyph: .edit, fallback: "pencil", label: "Edit in composer") {
                    state.removeQueuedMessage(tabId: tabId, queuedId: message.id)
                    DraftStore.shared[tabId].text = message.text
                }
                MessageActionButton(glyph: .x, fallback: "xmark", label: "Remove from queue") {
                    state.removeQueuedMessage(tabId: tabId, queuedId: message.id)
                }
                Button(action: { state.sendQueuedNow(tabId: tabId, queuedId: message.id) }) {
                    Text("Send now").font(.claude(.footnote)).padding(.horizontal, DT.L.cdsPadSm)
                }
                .buttonStyle(ClaudeChipButtonStyle())
                .claudeTooltip("Send now", shortcut: ComposerKeys.send, detail: "Stops Claude\u{2019}s current step so it reads this message next.")
            }
            .frame(height: DT.L.cdsHControlXs)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 12.z)
        .accessibilityLabel("Queued message actions")
    }
}
