import SwiftUI

/// The "Background tasks" pane of the side drawer, laid out like Claude.app's task pane
/// (`qK` / `uq` / `LK` / `SK` in ion/c9bd7af9c): a "Running" and a collapsible "Finished"
/// section of 36 px rows (name, elapsed time or status, a Stop button while running); a row
/// opens to the task's output (`max-h-[200px]` code box, pinned to the end while it grows);
/// an empty pane says "Background tasks appear here". Notes in docs/re/09-background-tasks.md.
struct BackgroundTasksPanel: View {
    @Environment(AppState.self) var state
    @ObservedObject var store: BackgroundTaskStore
    let sessionId: String?

    @State private var open: Set<String> = []
    @State private var finishedOpen = false

    var body: some View {
        let tasks = store.tasks(sessionId)
        let running = tasks.filter { $0.status == .running }
        let finished = tasks.filter { $0.status != .running }
        VStack(spacing: 0) {
            if tasks.isEmpty {
                VStack(spacing: 8.z) {
                    ClaudeIcon(glyph: .agentsSimple, px: 24, fallback: "person.2")
                    Text("Background tasks appear here")
                        .font(.claude(.body))
                }
                .foregroundStyle(ClaudeTheme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 32.z) {
                        if !running.isEmpty {
                            section("Running", count: running.count, collapsible: false, expanded: true, onToggle: {}) {
                                rows(running)
                            }
                        }
                        if !finished.isEmpty {
                            section("Finished", count: finished.count, failed: finished.filter { $0.status == .failed }.count,
                                    collapsible: true, expanded: finishedOpen, onToggle: { finishedOpen.toggle() }) {
                                rows(finished)
                            }
                        }
                    }
                    .padding(.horizontal, DT.L.cdsPadMd)
                    .padding(.vertical, DT.L.cdsPadMd)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let notice = store.notice {
                Text(notice)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DT.L.cdsPadMd)
                    .padding(.vertical, DT.L.cdsPadSm)
            }
        }
        .animation(ClaudeMotion.reveal, value: finishedOpen)
        .onReceive(HostUI.shared.$expandFinishedTasks) { want in
            if want { finishedOpen = true; HostUI.shared.expandFinishedTasks = false }
        }
    }

    @ViewBuilder
    private func rows(_ list: [BGTask]) -> some View {
        VStack(spacing: DT.L.cdsPadXs) {
            ForEach(list) { t in
                BackgroundTaskRow(
                    task: t,
                    sessionId: sessionId,
                    stopping: store.stopping.contains(t.id),
                    expanded: open.contains(t.id),
                    onToggle: {
                        withAnimation(ClaudeMotion.reveal) {
                            if open.contains(t.id) { open.remove(t.id) } else { open.insert(t.id) }
                        }
                    }
                )
            }
        }
    }

    /// Section heading: `text-footnote text-secondary`, min height 20, count in the muted colour;
    /// the finished section folds and shows "N failed" while folded (`lq`).
    private func section<Content: View>(
        _ title: String, count: Int, failed: Int = 0, collapsible: Bool, expanded: Bool,
        onToggle: @escaping () -> Void, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DT.L.cdsPadXs) {
            HStack(spacing: 0) {
                Button(action: onToggle) {
                    HStack(spacing: 4.z) {
                        if collapsible {
                            ClaudeIcon(glyph: expanded ? .caretDown : .caretRight, px: 12, fallback: expanded ? "chevron.down" : "chevron.right")
                        }
                        Text(title)
                        Text("\(count)").foregroundStyle(ClaudeTheme.textMuted)
                        if collapsible, !expanded, failed > 0 {
                            Text("\u{00B7}")
                            Text("\(failed) failed").foregroundStyle(ClaudeTheme.danger)
                        }
                    }
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(minHeight: 20.z)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudeBare)
                .disabled(!collapsible)
                Spacer(minLength: 0)
                if collapsible {
                    Button { store.clearFinished(session: sessionId ?? "") } label: {
                        ClaudeIcon(glyph: .trash, px: 16, fallback: "trash")
                    }
                    .buttonStyle(ClaudeIconButtonStyle(size: DT.L.cdsHControlXs))
                    .claudeTooltip("Clear finished tasks")
                }
            }
            if expanded { content() }
        }
    }
}

// MARK: - Row

private struct BackgroundTaskRow: View {
    @Environment(AppState.self) var state
    let task: BGTask
    let sessionId: String?
    let stopping: Bool
    let expanded: Bool
    let onToggle: () -> Void

    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .trailing) {
                Button(action: onToggle) {
                    HStack(spacing: DT.L.cdsPadXs) {
                        Text(task.description)
                            .font(.claude(.footnote))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: DT.L.cdsPadXs)
                        trailing
                    }
                    .padding(.leading, 6.z)
                    .padding(.trailing, task.status == .running ? 40.z : 6.z)
                    .frame(height: 36.z)
                    .background(
                        RoundedRectangle(cornerRadius: DT.L.cdsRadius, style: .continuous)
                            .fill(hovering ? ClaudeHover.fill : .clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudeBare)
                .onHover { hovering = $0 }
                .accessibilityLabel("Background task: \(task.description)")

                if task.status == .running {
                    Button {
                        guard let sessionId else { return }
                        Task { await state.stopBackgroundTask(session: sessionId, taskId: task.id) }
                    } label: {
                        ClaudeIcon(glyph: .stopFilled, px: 12, fallback: "stop.fill")
                            .opacity(stopping ? 0.5 : 1)
                    }
                    .buttonStyle(TaskStopButtonStyle())
                    .disabled(stopping)
                    .padding(.trailing, 12.z)
                    .claudeTooltip(stopping ? "Stopping\u{2026}" : "Stop this task")
                    .accessibilityLabel("Stop this task")
                }
            }
            if expanded {
                BackgroundTaskBody(task: task, sessionId: sessionId)
                    .padding(.leading, 12.z)
                    .padding(.trailing, DT.L.cdsPadMd)
                    .padding(.bottom, DT.L.cdsPadMd)
                    .transition(.opacity)
            }
        }
    }

    /// Right side of the row: the elapsed timer while running, "Stopping..." after a click,
    /// "Failed" / "Stopped" when over, otherwise how long it took (`de` in `LK`).
    @ViewBuilder
    private var trailing: some View {
        Group {
            switch task.status {
            case .running:
                if stopping {
                    Text("Stopping\u{2026}")
                } else {
                    ElapsedText(since: task.startedAt)
                }
            case .failed:
                Text("Failed").foregroundStyle(ClaudeTheme.danger)
            case .stopped:
                Text("Stopped")
            case .completed:
                if let d = duration { Text(ElapsedText.format(d)) }
            }
        }
        .font(.claude(.footnote))
        .foregroundStyle(ClaudeTheme.textSecondary)
        .monospacedDigit()
        .lineLimit(1)
    }

    private var duration: TimeInterval? {
        if let ms = task.durationMs { return ms / 1000 }
        if task.kind == .shell, let end = task.completedAt { return max(0, end.timeIntervalSince(task.startedAt)) }
        return nil
    }
}

/// Secondary xs icon button (`Fs`): 22.6 px square, hairline border, ghost fill on hover.
private struct TaskStopButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Inner(configuration: configuration)
    }

    private struct Inner: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .foregroundStyle(ClaudeTheme.textPrimary)
                .frame(width: DT.L.cdsHControlXs, height: DT.L.cdsHControlXs)
                .background(
                    RoundedRectangle(cornerRadius: DT.L.cdsRadius, style: .continuous)
                        .fill(hovering || configuration.isPressed ? ClaudeHover.buttonFill : .clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DT.L.cdsRadius, style: .continuous)
                        .strokeBorder(DT.C.cdsBorder, lineWidth: 1)
                )
                .contentShape(Rectangle())
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

/// "12s", "1m 3s", "2h 5m" ticking once a second.
struct ElapsedText: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { ctx in
            Text(Self.format(max(0, ctx.date.timeIntervalSince(since))))
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.down))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }
}

// MARK: - Opened row

/// What a row shows when opened (`SK`): a shell's output (live tail while it runs, the output
/// file once it ended), an agent's report or its prompt, and for a running subagent a field to
/// message it (`send_task_message`).
private struct BackgroundTaskBody: View {
    @Environment(AppState.self) var state
    let task: BGTask
    let sessionId: String?

    @State private var output: String?
    @State private var truncated = false
    @State private var loaded = false
    @State private var draft = ""
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: DT.L.cdsPadSm) {
            content
            if task.kind == .agent, task.status == .running { reply }
        }
        .task(id: "\(task.id)-\(task.status.rawValue)") { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if task.kind == .shell {
            if let output, !output.isEmpty {
                ClaudeClampedScroll(maxHeight: 200.z, stickToBottom: task.status == .running) {
                    Text(output)
                        .font(.claude(.code, mono: true))
                        .lineSpacing(ClaudeType.code.lineSpacing)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .textSelection(.enabled)
                }
                if truncated { note("Earlier output not shown") }
            } else if !loaded {
                note("Loading output\u{2026}")
            } else {
                note(task.status == .running ? "No output yet" : "No output captured.")
            }
        } else if let text = task.summary ?? task.prompt, !text.isEmpty {
            Text(text)
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            note(task.status == .running ? "No output yet" : "No output captured.")
        }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
    }

    private var reply: some View {
        HStack(spacing: DT.L.cdsPadXs) {
            TextField("Message this subagent", text: $draft)
                .textFieldStyle(.plain)
                .font(.claude(.footnote))
                .padding(.horizontal, 8.z)
                .frame(height: DT.L.cdsHControlXs)
                .background(RoundedRectangle(cornerRadius: DT.L.cdsRadius, style: .continuous).strokeBorder(DT.C.cdsBorder, lineWidth: 1))
                .onSubmit { Task { await send() } }
            Button { Task { await send() } } label: {
                ClaudeIcon(glyph: .arrowUp, px: 12, fallback: "arrow.up")
            }
            .buttonStyle(ClaudeIconButtonStyle(size: DT.L.cdsHControlXs, radius: DT.L.cdsRadius))
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || sending)
            .claudeTooltip("Send")
        }
    }

    private func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let sessionId, !sending else { return }
        sending = true
        let ok = await state.messageBackgroundTask(session: sessionId, taskId: task.id, text: text)
        sending = false
        if ok { draft = "" } else { state.bgTasks.notify("Failed to run subagent") }
    }

    /// Running shell: `get_task_output` every 2 s while the row stays open; ended shell: the
    /// output file the notification named. Re-runs when the status changes.
    private func load() async {
        guard task.kind == .shell else { return }
        if task.status == .running, let sessionId {
            while !Task.isCancelled {
                if let r = await state.backgroundTaskOutput(session: sessionId, taskId: task.id) {
                    output = r.text
                    truncated = r.truncated
                }
                loaded = true
                try? await Task.sleep(for: .seconds(2))
            }
        } else if let file = task.outputFile {
            let text = await Task.detached { Self.tail(of: file) }.value
            if let text { output = text }
            loaded = true
        } else {
            loaded = true
        }
    }

    nonisolated private static func tail(of path: String, limit: Int = 64 * 1024) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(limit) ? size - UInt64(limit) : 0)
        guard let data = try? h.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
