import AppKit
import SwiftUI

/// The window. Its content is the AppKit shell (WindowShell.swift): sidebar, title bar and tab bar,
/// feed pane and right panels are separate views, each in its own small NSHostingView, so a state
/// change in the feed lays out the feed pane only (docs/perf/appkit-shell.md). What stays here is what
/// belongs to the window as a whole: sheets, overlays, plumbing.
struct MainWindowView: View {
    @Environment(AppState.self) var state

    private var showRenameBinding: Binding<Bool> {
        Binding(
            get: { state.renameTargetSessionId != nil && state.renameTargetSessionId != state.activeTab?.sessionId },
            set: { if !$0 { state.renameTargetSessionId = nil } }
        )
    }

    var body: some View {
        // A zoom change rebuilds the shell so every `.z` / DT.L size is re-read.
        ShellRepresentable(state: state)
            .id(state.uiZoom)
            .tooltipRoot()
        .background(ClaudeTheme.bgCanvas)
        .background(WindowChromeAttacher())
        .overlay { FeatureOverlays() }
        .ignoresSafeArea(.all, edges: .top)
        .sessionPlumbing()
        .sheet(isPresented: state.binding(\.showQuickSwitcher), onDismiss: { HostUI.shared.switcherQuery = "" }) {
            QuickSwitcherSheet().environment(state).tooltipRoot()
        }
        .sheet(isPresented: state.binding(\.showSettingsSheet)) {
            SettingsModalView().environment(state).tooltipRoot()
        }
        .sheet(isPresented: state.binding(\.showShortcutsSheet)) {
            KeyboardShortcutsModalView().tooltipRoot()
        }
        .sheet(isPresented: state.binding(\.showMemoryModal)) {
            if let tab = state.activeTab {
                MemoryDialogView(tabId: tab.id).environment(state).tooltipRoot()
            }
        }
        .sheet(isPresented: state.binding(\.showMCPDialog)) {
            if let tab = state.activeTab {
                MCPServersDialog(tab: tab, state: state).environment(state).tooltipRoot()
            }
        }
        .modifier(HostDialogsModifier(state: state))
        .sheet(isPresented: showRenameBinding) {
            RenameSessionSheet().environment(state).tooltipRoot()
        }
        .sheet(isPresented: state.binding(\.showNewSectionSheet)) {
            NewSectionSheet().environment(state).tooltipRoot()
        }
        .overlay {
            // Claude.app's image viewer (ImageLightbox.swift); it animates its own opening and closing.
            if let box = state.lightbox {
                ImageLightbox(start: box).id(box.items.map(\.id).joined() + "\(box.index)")
            }
        }
    }
}

/// Window width for the views that depend on it (the breadcrumb bar shows from 900 px). Its own
/// small object, so a width change re-renders only its readers.
@MainActor @Observable
final class ShellMetrics {
    static let shared = ShellMetrics()
    var windowWidth: CGFloat = 1380.z
    /// The natural height of the title bar, banners, breadcrumbs and tab strip, reported by the header
    /// itself (a hosting view's intrinsic size does not follow content that appears later).
    var headerHeight: CGFloat = 0
}

/// The feed and the composer of the active tab, with the jump button, find bar and bottom dock. Its own
/// hosting view: any state here lays out this pane only.
struct FeedPane: View {
    @Environment(AppState.self) var state
    @State private var scrollToBottomTrigger = 0
    @State private var showJumpToBottom = false
    /// The reading position for the chapter rail. A plain reference in @State, so a change redraws
    /// only the rail (it observes it), not this pane and the whole feed (2026-12-03: scrolling a
    /// 1200-row session re-built every row at each row boundary, frames up to 150 ms).
    @State private var readingPos = FeedReadingPosition()
    @State private var scrollToRowRequest: (row: Int, nonce: Int)? = nil
    @State private var jumpNonce = 0
    @ObservedObject private var reveal = SearchReveal.shared
    @ObservedObject private var find = SessionFindModel.shared
    /// Which feed engine draws, read from FeedBench's `engine` alone: observing the whole FeedBench
    /// re-rendered the pane on every bench tick (columnOverride), half the main thread in a resize.
    @State private var feedIsAppKit = FeedBench.shared.engine == .appkit

    var body: some View {
        VStack(spacing: 0) {
        if let tab = state.activeTab {
            ZStack(alignment: .bottom) {
                ClaudeTheme.bgCanvas

                if tab.isLoadingTranscript {
                    VStack {
                        ClaudeStarburst(size: 22.z, spinning: true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !tab.transcript.hasMessages && tab.streamingBlocks.isEmpty {
                    EmptySessionLanding(tab: tab)
                } else {
                    FeedRowsHost(tab: tab, viewMode: state.transcriptViewMode, observe: !feedIsAppKit) { rows in
                    ZStack(alignment: .leading) {
                        MessageListView(
                            tabId: tab.id,
                            rows: rows,
                            viewMode: state.transcriptViewMode,
                            scrollToBottomTrigger: scrollToBottomTrigger,
                            scrollToRowRequest: scrollToRowRequest,
                            revealRequest: reveal.request.flatMap { $0.sessionId == tab.sessionId ? (uuid: $0.uuid, nonce: $0.nonce) : nil },
                            showJumpToBottom: $showJumpToBottom,
                            readingPos: readingPos,
                            onFork: { state.forkActiveSession() },
                            onRewind: { state.requestRewind(messageId: $0) },
                            onTogglePin: {
                                if let sid = tab.sessionId {
                                    let pinned = state.activeSessionSummary?.isPinned ?? false
                                    state.updateMeta(sessionId: sid, projectId: tab.projectId, pinned: !pinned)
                                }
                            },
                            onSendPrompt: { prompt in
                                state.sendQuickPrompt(prompt)
                            },
                            onOpenArtifact: { path in
                                state.openArtifactFile(path)
                            },
                            onQuote: { text, label in
                                state.quoteInComposer(text, sourceLabel: label)
                            },
                            onAskSideChat: { text in
                                state.askInSideChat(text)
                            },
                            onDictateReply: { state.toggleDictation() },
                            onOpenLightbox: { state.lightbox = $0 },
                            onOpenSessionLink: { href in
                                _ = state.openLinkedSession(href: href)
                            },
                            hasOlder: tab.hasOlderMessages,
                            tail: FeedTail(tab),
                            onReachTop: { state.loadOlderMessages(tabId: tab.id) },
                            liveRows: { [viewMode = state.transcriptViewMode] in
                                UnreadLine.shared.apply(FeedRowsCache.shared.rows(tabId: tab.id, messages: tab.messages,
                                                          streaming: StreamText.shared.merged(tabId: tab.id, tab.streamingBlocks),
                                                          viewMode: viewMode).rows, session: tab.sessionId ?? tab.id)
                            },
                            appState: state
                        )

                        let chapters = FeedBuilder.chapters(rows)
                        if !chapters.isEmpty {
                            FeedChapterRail(
                                titles: chapters.map(\.title),
                                rows: chapters.map(\.row),
                                pos: readingPos,
                                onSelect: { idx in
                                    jumpNonce += 1
                                    scrollToRowRequest = (row: chapters[idx].row, nonce: jumpNonce)
                                }
                            )
                        }
                    }
                    }
                }

                if find.visible {
                    SessionFindBar(model: find)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(.top, 10.z)
                        .padding(.trailing, 18.z)
                }

                if showJumpToBottom && tab.transcript.hasMessages {
                    let isRunning = tab.status == .running || tab.status == .starting
                    Button(action: { scrollToBottomTrigger += 1 }) {
                        Group {
                            if isRunning {
                                HStack(spacing: 3.z) {
                                    Circle().fill(ClaudeTheme.accent).frame(width: 4.z, height: 4.z)
                                    Circle().fill(ClaudeTheme.accent).frame(width: 4.z, height: 4.z)
                                    Circle().fill(ClaudeTheme.accent).frame(width: 4.z, height: 4.z)
                                }
                            } else {
                                ClaudeSymbol("arrow.down", px: 16)
                                    .font(.claude(.body, weight: .medium))
                                    .foregroundStyle(ClaudeTheme.textPrimary)
                            }
                        }
                        .frame(width: 34.z, height: 34.z)
                        .background(ClaudeTheme.bgSurface.opacity(0.95))
                        .clipShape(Circle())
                        .overlay(Circle().stroke(ClaudeTheme.borderMedium, lineWidth: 1))
                        .shadow(color: .black.opacity(0.26), radius: 8.z, y: 2.z)
                    }
                    .buttonStyle(.claudeGhost)
                    .padding(.bottom, 12.z)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }

            FeedBottomDock(tab: tab)
        } else {
            ClaudeTheme.bgCanvas
        }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeTheme.bgCanvas)
        .onReceive(FeedBench.shared.$engine) { feedIsAppKit = $0 == .appkit }
    }
}

private struct FeedBottomDock: View {
    @Environment(AppState.self) var state
    let tab: OpenTab

    var body: some View {
        VStack(spacing: 8.z) {
            if let sub = tab.subagentStatus {
                HStack(spacing: 7.z) {
                    ClaudeStarburst(size: 12.z, spinning: true)
                    Text(sub)
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12.z)
                .padding(.vertical, 6.z)
                .background(ClaudeTheme.bgSurface)
                .clipShape(RoundedRectangle(cornerRadius: 10.z))
                .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
            }

            if let err = tab.errorBanner {
                HStack(spacing: 8.z) {
                    ClaudeSymbol("exclamationmark.triangle.fill", px: 16)
                        .foregroundStyle(ClaudeTheme.danger)
                    Text(err)
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") {
                        if let idx = state.activeTabIndex {
                            state.tabs[idx].errorBanner = nil
                        }
                    }
                    .buttonStyle(.claudeGhost)
                    .font(.claude(.caption, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .padding(10.z)
                .background(ClaudeTheme.danger.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10.z))
            }

            ForEach(tab.pendingPermissions) { perm in
                PermissionBannerView(
                    permission: perm,
                    onAllow: { state.respondToPermission(tabId: tab.id, perm: perm, allow: true, always: false) },
                    onAlwaysAllow: { state.respondToPermission(tabId: tab.id, perm: perm, allow: true, always: true) },
                    onDeny: { state.respondToPermission(tabId: tab.id, perm: perm, allow: false, always: false) }
                )
            }

            AutoResumeDockView(tab: tab)

            HolderBanner(tab: tab)

            ComposerView(tabId: tab.id)
        }
        .frame(maxWidth: 760.z)
        .padding(.horizontal, 32.z)
        .padding(.bottom, 14.z)
        .padding(.top, 4.z)
        .frame(maxWidth: .infinity)
        .background(ClaudeTheme.bgCanvas)
    }
}

/// The Environment & Context panel (the right panel opened with the list button).
struct EnvironmentPane: View {
    @Environment(AppState.self) var state
    var body: some View {
        if let tab = state.activeTab { EnvironmentPanelView(tab: tab) } else { Color.clear }
    }
}

/// The Split Workspace Drawer (Changes, Browser, Files, Terminal, Side chat, Tasks).
struct WorkspaceDrawerPane: View {
    @Environment(AppState.self) var state
    var body: some View {
        if let tab = state.activeTab { WorkspaceDrawerView(tab: tab) } else { Color.clear }
    }
}

/// The zoom pill (Ctrl/Cmd + / - / 0), shown briefly.
struct ZoomHud: View {
    @Environment(AppState.self) var state
    var body: some View {
        HStack(spacing: 8.z) {
            Text("\(Int((state.uiZoom * 100).rounded()))%")
                .font(.claude(.code, weight: .semibold, mono: true))
                .foregroundStyle(ClaudeTheme.textPrimary)
            if abs(state.uiZoom - 1.0) > 0.01 {
                Button("Reset") { state.resetZoom() }
                    .buttonStyle(.claudeGhost)
                    .font(.claude(.caption, weight: .medium))
                    .foregroundStyle(ClaudeTheme.accent)
            }
        }
        .padding(.horizontal, 12.z)
        .padding(.vertical, 6.z)
        .background(ClaudeTheme.bgSurface.opacity(0.96))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(ClaudeTheme.borderMedium, lineWidth: 1))
        .shadow(color: .black.opacity(0.26), radius: 12.z, y: 4.z)
        .padding(14.z)
    }
}

/// Interactive Session Breadcrumbs Trail (parent->child fork lineage + recent & linked sessions - cleaner & faster than Claude.app!).
/// Session chapters rail (`ion/cf74bc599` `uI`, `nav.epitaxy-toc`): one 2 px bar per chapter on an 8 px
/// pitch at the left edge, `top-[20px] bottom-[32px]`. The active chapter is `bg-alpha-8`, the others
/// `bg-alpha-3` scaled to 9/14 of the width; the bar is `--chat-gutter * 3/8 + 2` wide (gutter 32 here:
/// the column is narrower than the pane in every normal window). Hover or focus opens the chapter list
/// (`rounded-lg w-max min-w-[232px] max-w-[320px] max-h-full overflow-y-auto py-sm`).
/// Which feed row is at the top of the viewport; written by the feed, observed only by the rail.
@MainActor final class FeedReadingPosition: ObservableObject {
    @Published private(set) var row = 0
    func set(_ r: Int) { if row != r { row = r } }
}

private struct FeedChapterRail: View {
    let titles: [String]
    let rows: [Int]
    @ObservedObject var pos: FeedReadingPosition
    private var activeIdx: Int { max(0, rows.lastIndex { $0 <= pos.row } ?? 0) }
    let onSelect: (Int) -> Void
    @State private var open = false

    private let gutter: CGFloat = 32.z

    private var barWidth: CGFloat { gutter * 3 / 8 + 2.z }
    private func bar(_ idx: Int) -> some View {
        let on = idx == activeIdx
        return RoundedRectangle(cornerRadius: 1.z)
            .fill(on ? DT.C.cdsAlpha8 : DT.C.cdsAlpha3)
            .frame(width: barWidth, height: 2.z)
            .scaleEffect(x: on ? 1 : 9.0 / 14.0, y: 1, anchor: .leading)
            .frame(height: 8.z)
            .animation(.easeOut(duration: DT.T.cdsDurBase), value: activeIdx)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<titles.count, id: \.self) { idx in bar(idx) }
        }
        .padding(.leading, gutter * 3 / 16)
        .padding(.vertical, 5.z)
        .padding(.trailing, 10.z)
        .contentShape(Rectangle())
        .accessibilityLabel("Session chapters")
        .claudeOnHover { open = $0 }
        .overlay(alignment: .topLeading) {
            if open {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(titles.enumerated()), id: \.offset) { idx, title in
                            Button(action: { onSelect(idx) }) {
                                Text(title)
                                    .font(.claude(.body))
                                    .foregroundStyle(idx == activeIdx ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, DT.L.cdsPadMd)
                                    .padding(.vertical, DT.L.cdsPadXs)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.claudeGhost)
                        }
                    }
                    .padding(.vertical, DT.L.cdsPadSm)
                }
                .frame(minWidth: 232.z, maxWidth: 320.z)
                .frame(height: min(CGFloat(titles.count) * (ClaudeType.body.lineHeight + 2 * DT.L.cdsPadXs) + 2 * DT.L.cdsPadSm, 360.z))
                .background(RoundedRectangle(cornerRadius: DT.L.radiusLg, style: .continuous).fill(DT.C.cdsSurface3))
                .overlay(RoundedRectangle(cornerRadius: DT.L.radiusLg, style: .continuous).strokeBorder(DT.C.cdsBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 10.z, y: 4.z)
                .offset(x: 14.z, y: 0)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: open)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 20.z)
    }
}

/// Cute pixel-art terracotta Claude robot mascot perched on the Empty New Session card (1:1 empty_new_session_1512x949_dark.png!).
private struct ClaudePixelMascot: View {
    var body: some View {
        Canvas { ctx, size in
            let color = DT.C.cdsClay
            let eyeColor = DT.C.cdsBlack
            let u = size.width / 12.0
            func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: Color = color) {
                ctx.fill(Path(CGRect(x: x * u, y: y * u, width: w * u, height: h * u)), with: .color(c))
            }
            // Body
            rect(2, 1, 8, 5)
            // Side arms
            rect(1, 3, 1, 2)
            rect(10, 3, 1, 2)
            // Eyes
            rect(3.5, 2.5, 1, 1.5, eyeColor)
            rect(7.5, 2.5, 1, 1.5, eyeColor)
            // 4 legs
            rect(2.5, 6, 1.2, 1.8)
            rect(4.5, 6, 1.2, 1.8)
            rect(6.3, 6, 1.2, 1.8)
            rect(8.3, 6, 1.2, 1.8)
        }
        .frame(width: 34.z, height: 22.z)
    }
}

/// Exact 1:1 clone of Claude.app's Empty New Session landing (empty_new_session_1512x949_dark.png).
private struct EmptySessionLanding: View {
    @Environment(AppState.self) var state
    let tab: OpenTab
    @State private var showMoreWaiting = false

    private var waitingOrRecent: [SessionSummary] {
        let waiting = state.sessions.filter { $0.hasPendingPermission || $0.isUnread || $0.status == .running }
        return waiting.isEmpty ? Array(state.sessions.prefix(6)) : Array(waiting.prefix(6))
    }

    var body: some View {
        VStack(spacing: 12.z) {
            // Card 1: Environment & Project selector with pixel terracotta mascot perched on top-right!
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    Button(action: { state.pickFolderForNewTab() }) {
                        HStack(spacing: 10.z) {
                            ClaudeSymbol("laptopcomputer", px: 16)
                                .font(.claude(.body))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                            Text(URL(fileURLWithPath: tab.cwd).lastPathComponent)
                                .font(.claude(.body, weight: .medium))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 16.z)
                        .padding(.vertical, 13.z)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.claudeGhost)

                    Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

                    Menu {
                        Button("Choose folder…") {
                            state.pickFolderForNewTab()
                        }
                        if !state.projects.isEmpty {
                            Divider()
                            ForEach(state.projects.prefix(10)) { proj in
                                Button(proj.name) {
                                    state.openNewTab(cwd: proj.cwd)
                                }
                            }
                        }
                    } label: {
                        (Text("Choose environment")
                            .font(.claude(.body, weight: .regular))
                            .foregroundColor(ClaudeTheme.textSecondary)
                        + Text("  ⌄")
                            .font(.claude(.caption, weight: .medium))
                            .foregroundColor(ClaudeTheme.textSecondary.opacity(0.75))
                            .baselineOffset(2.0))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16.z)
                            .padding(.vertical, 12.z)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                }
                .background(ClaudeTheme.bgSurface.opacity(0.45))
                .clipShape(RoundedRectangle(cornerRadius: 12.z))
                .overlay(RoundedRectangle(cornerRadius: 12.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))

                ClaudePixelMascot()
                    .offset(x: (-14).z, y: (-17).z)
            }
            .frame(width: 396.z)

            // Card 2: Waiting / Recent sessions quick-resume card (1:1 empty_new_session_1512x949_dark.png!)
            if !waitingOrRecent.isEmpty {
                let visibleCount = showMoreWaiting ? waitingOrRecent.count : min(2, waitingOrRecent.count)
                let hiddenCount = max(0, waitingOrRecent.count - visibleCount)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(waitingOrRecent.prefix(visibleCount).enumerated()), id: \.element.id) { idx, sess in
                        Button(action: { state.openSession(sess) }) {
                            HStack(spacing: 8.z) {
                                Text(sess.hasPendingPermission || sess.isUnread ? "Waiting" : "Recent")
                                    .font(.claude(.footnote, weight: .medium))
                                    .foregroundStyle(
                                        sess.hasPendingPermission || sess.isUnread
                                            ? ClaudeTheme.accent
                                            : ClaudeTheme.textSecondary
                                    )
                                Text(sess.title)
                                    .font(.claude(.body, weight: .regular))
                                    .foregroundStyle(ClaudeTheme.textPrimary.opacity(0.92))
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 16.z)
                            .padding(.vertical, 10.z)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.claudeGhost)
                    }

                    if hiddenCount > 0 || showMoreWaiting {
                        Button(action: { withAnimation(ClaudeMotion.reveal) { showMoreWaiting.toggle() } }) {
                            HStack(spacing: 6.z) {
                                Text(showMoreWaiting ? "Show fewer sessions" : "Claude is waiting in \(hiddenCount) more sessions")
                                    .font(.claude(.footnote, weight: .regular))
                                    .foregroundStyle(ClaudeTheme.textSecondary)
                                ClaudeSymbol(showMoreWaiting ? "chevron.up" : "chevron.down", px: 12)
                                    .font(.claude(.micro, weight: .medium))
                                    .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.75))
                                Spacer()
                            }
                            .padding(.horizontal, 16.z)
                            .padding(.vertical, 10.z)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.claudeGhost)
                    }
                }
                .padding(.vertical, 4.z)
                .background(ClaudeTheme.bgSurface.opacity(0.45))
                .clipShape(RoundedRectangle(cornerRadius: 12.z))
                .overlay(RoundedRectangle(cornerRadius: 12.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                .frame(width: 396.z)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RenameSessionSheet: View {
    @Environment(AppState.self) var state

    var body: some View {
        VStack(alignment: .leading, spacing: 14.z) {
            Text("Rename session")
                .font(.claude(.heading, weight: .semibold))
            TextField("Session title", text: state.binding(\.renameDraftText))
                .textFieldStyle(.roundedBorder)
                .onSubmit { state.commitRename() }
            HStack {
                Spacer()
                Button("Cancel") { state.renameTargetSessionId = nil }
                Button("Save") { state.commitRename() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18.z)
        .frame(width: 360.z)
    }
}

private struct NewSectionSheet: View {
    @Environment(AppState.self) var state

    var body: some View {
        VStack(alignment: .leading, spacing: 14.z) {
            Text("New sidebar section")
                .font(.claude(.heading, weight: .semibold))
            TextField("e.g. Enterprise Projects", text: state.binding(\.newSectionDraft))
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    state.createSection(name: state.newSectionDraft)
                    state.showNewSectionSheet = false
                }
            HStack {
                Spacer()
                Button("Cancel") { state.showNewSectionSheet = false }
                Button("Create") {
                    state.createSection(name: state.newSectionDraft)
                    state.showNewSectionSheet = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18.z)
        .frame(width: 340.z)
    }
}

/// 1:1 Claude.app ⌘K Command Palette with filter tabs + bottom keyboard legend (menus/cmd_k_1512x949_dark.png).
private struct QuickSwitcherSheet: View {
    @Environment(AppState.self) var state
    @State private var query = HostUI.shared.switcherQuery
    @State private var selectedFilter: SwitcherFilter = .all
    @StateObject private var search = MessageSearchModel()
    @Environment(\.dismiss) private var dismiss

    private var inMessages: Bool { selectedFilter == .messages }
    /// Tabs that look in message text too: Messages itself, and All (its top hits).
    private var searchesMessages: Bool { selectedFilter == .messages || selectedFilter == .all }
    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }

    private struct SwitcherAction: Identifiable {
        let icon: String, title: String, key: String
        let run: (AppState) -> Void
        var id: String { title }
    }

    private static let actions: [SwitcherAction] = [
        SwitcherAction(icon: "square.and.pencil", title: "New session", key: "⌘N") { $0.openNewTab() },
        SwitcherAction(icon: "folder.badge.plus", title: "Open folder…", key: "⌘O") { $0.pickFolderForNewTab() },
        SwitcherAction(icon: "gearshape", title: "Settings", key: "⌘,") { $0.showSettingsSheet = true },
        SwitcherAction(icon: "keyboard", title: "Keyboard shortcuts", key: "⌘/") { $0.showShortcutsSheet = true },
    ]

    /// Actions whose name holds the query; all of them on the Actions tab or with no query.
    private var matchingActions: [SwitcherAction] {
        guard selectedFilter == .all || selectedFilter == .actions else { return [] }
        let q = trimmed.lowercased()
        if q.isEmpty { return Self.actions }
        return Self.actions.filter { $0.title.lowercased().contains(q) }
    }

    /// The best message hits for the All tab; the rest is one click away in Messages.
    private var topMessageHits: [SearchHit] {
        guard selectedFilter == .all, !trimmed.isEmpty else { return [] }
        return Array(search.flat.prefix(5))
    }

    /// Enter on the All, Sessions, Projects and Actions tabs: the first row shown.
    private func openFirst() {
        if let s = matchingSessions.first, !trimmed.isEmpty || selectedFilter == .sessions {
            state.openSession(s); dismiss()
        } else if let p = matchingProjects.first {
            state.openNewTab(cwd: p.cwd); dismiss()
        } else if let a = matchingActions.first, !trimmed.isEmpty || selectedFilter == .actions {
            dismiss(); a.run(state)
        } else if let h = topMessageHits.first {
            if search.open(h) { dismiss() }
        }
    }

    enum SwitcherFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case sessions = "Sessions"
        case projects = "Projects"
        case actions = "Actions"
        case messages = "Messages"
        var id: String { rawValue }
    }

    var matchingSessions: [SessionSummary] {
        guard selectedFilter == .all || selectedFilter == .sessions else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return Array(state.sessions.prefix(15)) }
        return state.sessions.filter {
            $0.title.lowercased().contains(q)
                || $0.projectName.lowercased().contains(q)
                || ($0.gitBranch?.lowercased().contains(q) ?? false)
        }.prefix(20).map { $0 }
    }

    var matchingProjects: [ProjectSummary] {
        guard selectedFilter == .projects || (selectedFilter == .all && !query.isEmpty) else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return Array(state.projects.prefix(12)) }
        return state.projects.filter {
            $0.name.lowercased().contains(q) || $0.cwd.lowercased().contains(q)
        }.prefix(10).map { $0 }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10.z) {
                ClaudeSymbol("magnifyingglass", px: 16)
                    .font(.claude(.heading))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                TextField(inMessages ? "Search messages…" : "Search sessions, projects, actions…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.claude(.heading))
                    .onChange(of: query) { _, q in if searchesMessages { search.setQuery(q) } }
                    .onSubmit {
                        if inMessages { if search.openSelected() { dismiss() } } else { openFirst() }
                    }
                    .onKeyPress(.upArrow) { if inMessages { search.move(-1); return .handled }; return .ignored }
                    .onKeyPress(.downArrow) { if inMessages { search.move(1); return .handled }; return .ignored }
                Button("Esc") { dismiss() }
                    .buttonStyle(.claudeGhost)
                    .font(.claude(.caption, mono: true))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 6.z)
                    .padding(.vertical, 2.z)
                    .background(ClaudeTheme.bgHover)
                    .clipShape(RoundedRectangle(cornerRadius: 4.z))
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16.z)
            .padding(.vertical, 13.z)

            // Category filter tabs (1:1 cmd_k_1512x949_dark.png!)
            HStack(spacing: 6.z) {
                ForEach(SwitcherFilter.allCases) { tab in
                    Button(action: {
                        selectedFilter = tab
                        if tab == .messages || tab == .all { search.setQuery(query) }
                    }) {
                        Text(tab.rawValue)
                            .font(.claude(.footnote, weight: selectedFilter == tab ? .semibold : .regular))
                            .foregroundStyle(selectedFilter == tab ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                            .padding(.horizontal, 10.z)
                            .padding(.vertical, 4.z)
                            .background(
                                Capsule().fill(selectedFilter == tab ? ClaudeTheme.bgHover : Color.clear)
                            )
                    }
                    .buttonStyle(.claudeGhost)
                }
                Spacer()
            }
            .padding(.horizontal, 14.z)
            .padding(.bottom, 10.z)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            if inMessages {
                MessageSearchPane(model: search, onOpened: { dismiss() })
            } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2.z) {
                    if !matchingSessions.isEmpty {
                        sectionHeader("Recents")
                        ForEach(matchingSessions) { session in
                            Button(action: {
                                state.openSession(session)
                                dismiss()
                            }) {
                                HStack(spacing: 9.z) {
                                    ClaudeSymbol("chevron.left.forwardslash.chevron.right", px: 12)
                                        .font(.claude(.caption))
                                        .foregroundStyle(ClaudeTheme.textSecondary)
                                        .frame(width: 16.z)
                                    Text(session.title)
                                        .font(.claude(.body, weight: .medium))
                                        .foregroundStyle(ClaudeTheme.textPrimary)
                                        .lineLimit(1)
                                    Text("· \(session.projectName)")
                                        .font(.claude(.footnote))
                                        .foregroundStyle(ClaudeTheme.textSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                    if session.status == .running {
                                        Circle().fill(ClaudeTheme.accent).frame(width: 6.z, height: 6.z)
                                    }
                                }
                                .padding(.horizontal, 14.z)
                                .padding(.vertical, 8.z)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.claudeGhost)
                        }
                    }

                    if !matchingProjects.isEmpty {
                        sectionHeader("Projects")
                        ForEach(matchingProjects) { proj in
                            Button(action: {
                                state.openNewTab(cwd: proj.cwd)
                                dismiss()
                            }) {
                                HStack(spacing: 9.z) {
                                    ClaudeSymbol("folder", px: 14)
                                        .font(.claude(.footnote))
                                        .foregroundStyle(ClaudeTheme.textSecondary)
                                        .frame(width: 16.z)
                                    Text(proj.name)
                                        .font(.claude(.body, weight: .medium))
                                        .foregroundStyle(ClaudeTheme.textPrimary)
                                    Text(proj.cwd)
                                        .font(.claude(.caption))
                                        .foregroundStyle(ClaudeTheme.textSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 14.z)
                                .padding(.vertical, 8.z)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.claudeGhost)
                        }
                    }

                    if !matchingActions.isEmpty {
                        sectionHeader("Actions")
                        ForEach(matchingActions) { a in
                            actionRow(icon: a.icon, title: a.title, key: a.key) {
                                dismiss()
                                a.run(state)
                            }
                        }
                    }

                    if !topMessageHits.isEmpty {
                        sectionHeader("Messages")
                        ForEach(topMessageHits) { h in
                            MessageHitRow(hit: h, showSession: true) { if search.open(h) { dismiss() } }
                        }
                        Button {
                            selectedFilter = .messages
                        } label: {
                            HStack(spacing: 9.z) {
                                ClaudeSymbol("text.magnifyingglass", px: 14)
                                    .font(.claude(.footnote))
                                    .foregroundStyle(ClaudeTheme.textSecondary)
                                    .frame(width: 16.z)
                                Text("Show all messages")
                                    .font(.claude(.body))
                                    .foregroundStyle(ClaudeTheme.textPrimary)
                                Spacer()
                            }
                            .padding(.horizontal, 14.z)
                            .padding(.vertical, 7.z)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.claudeGhost)
                    }
                }
                .padding(.vertical, 6.z)
            }
            }

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            // Bottom keyboard legend (1:1 cmd_k_1512x949_dark.png!)
            HStack(spacing: 16.z) {
                legendItem("Close", "Esc")
                legendItem("Open", "↵")
                legendItem("Settings", "⌘,")
                Spacer()
                Text(search.indexedSessions > 0 ? "\(search.indexedSessions) sessions indexed" : "")
                    .font(.claude(.caption, mono: true))
                    .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.7))
            }
            .padding(.horizontal, 14.z)
            .padding(.vertical, 8.z)
            .background(ClaudeTheme.bgSidebar)
        }
        .background(ClaudeTheme.bgSurface)
        .frame(width: 620.z, height: inMessages ? 560.z : 470.z)
        .onAppear {
            search.state = state
            search.loadStatus()
            if !startInMessagesIfAsked(), !trimmed.isEmpty { search.setQuery(query) }
        }
        .onChange(of: state.switcherOpensMessages) { _, _ in startInMessagesIfAsked() }
    }

    /// ⌘⇧K: straight into the Messages scope.
    @discardableResult
    private func startInMessagesIfAsked() -> Bool {
        guard state.switcherOpensMessages else { return false }
        state.switcherOpensMessages = false
        selectedFilter = .messages
        search.state = state
        search.setQuery(query)
        return true
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.claude(.caption, weight: .medium))
            .foregroundStyle(ClaudeTheme.textSecondary)
            .padding(.horizontal, 14.z)
            .padding(.top, 8.z)
            .padding(.bottom, 3.z)
    }

    private func actionRow(icon: String, title: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9.z) {
                ClaudeSymbol(icon, px: 14)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(width: 16.z)
                Text(title)
                    .font(.claude(.body))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Text(key)
                    .font(.claude(.caption, mono: true))
                    .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.75))
            }
            .padding(.horizontal, 14.z)
            .padding(.vertical, 7.z)
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
    }

    private func legendItem(_ label: String, _ key: String) -> some View {
        HStack(spacing: 5.z) {
            Text(label)
                .font(.claude(.caption))
                .foregroundStyle(ClaudeTheme.textSecondary)
            Text(key)
                .font(.claude(.caption, mono: true))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .padding(.horizontal, 5.z)
                .padding(.vertical, 1.5.z)
                .background(ClaudeTheme.bgHover)
                .clipShape(RoundedRectangle(cornerRadius: 4.z))
        }
    }
}
