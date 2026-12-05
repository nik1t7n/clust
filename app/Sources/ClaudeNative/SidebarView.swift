import AppKit
import SwiftUI

/// Sidebar width rules of Claude.app (`sR` in its dframe store: min 200, max 420, default 288,
/// the user's value persisted as `sidebarWidth`). All values are CSS px.
@MainActor
enum SidebarGeometry {
    /// Claude.app's 200, but never narrower than the sidebar's own title row. Why (2026-12-05): at
    /// the owner's 230 px the row (window buttons, toggle, back, forward, search, new session,
    /// Code) did not fit, SwiftUI centred the overflow, and the toggle slid onto the window buttons
    /// while Code was cut at the sidebar edge. The row's width is measured from its parts, so a
    /// zoom change, full screen or another window-button width moves the floor with it.
    static var minWidth: CGFloat { max(200, titleRowWidth) } // zoom:raw
    /// The title row's width in CSS px: leading inset, two groups of three controls, the 8 px
    /// minimum gap between them and the 8 px trailing pad (`SidebarView`'s top bar).
    static var titleRowWidth: CGFloat {
        let chrome = WindowChrome.shared
        let lead = chrome.isFullScreen ? 13.z : chrome.spacer + 12.z
        let group = 3 * DT.L.cdsHControlSm + 2 * 2.z
        return ceil((lead + 2 * group + 8.z + 8.z) / UIZoom.factor)
    }
    static let maxWidth: CGFloat = 420 // zoom:raw
    static let defaultWidth: CGFloat = 288 // zoom:raw
    private static let key = "sidebarWidthCss"

    static func clamp(_ w: CGFloat) -> CGFloat { min(maxWidth, max(minWidth, w)) }
    /// True once the user dragged the handle here; until then Claude.app's stored value rules.
    static var hasUserWidth: Bool { Prefs.store.object(forKey: key) != nil }
    static func initialWidth() -> CGFloat {
        hasUserWidth ? clamp(CGFloat(Prefs.store.double(forKey: key))) : defaultWidth
    }
    static func save(_ w: CGFloat) { Prefs.store.set(Double(w), forKey: key) }
}

/// Live sidebar width (CSS px). Its own tiny ObservableObject, not part of AppState: a drag
/// changes this value 60 to 120 times a second and only `SidebarColumn` reads it, so no other
/// view body is re-evaluated while dragging (AppState publishes would invalidate every view that
/// observes it, the transcript included).
@MainActor
final class SidebarWidth: ObservableObject {
    static let shared = SidebarWidth()
    @Published private(set) var css: CGFloat = SidebarGeometry.initialWidth()
    private var seeded = false

    /// Claude.app's stored width seeds the clone once, until the user has dragged here.
    func seed(fromClaudeApp w: CGFloat) {
        guard !seeded, !SidebarGeometry.hasUserWidth else { return }
        seeded = true
        css = SidebarGeometry.clamp(w)
    }

    /// While dragging: clamped to Claude.app's range, never animated, never persisted.
    func drag(to w: CGFloat) {
        seeded = true
        FeedFreeze.shared.hold("sidebar", until: 0.15)
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { css = SidebarGeometry.clamp(w) }
    }

    func commit() {
        SidebarGeometry.save(css)
        FeedFreeze.shared.release("sidebar")
    }
}

/// The sidebar at its live width. The only reader of `SidebarWidth`.
struct SidebarColumn: View {
    @ObservedObject private var width = SidebarWidth.shared
    @ObservedObject private var chrome = WindowChrome.shared

    var body: some View {
        // Clamped at read too: the floor moves with the window buttons and the zoom.
        SidebarView().frame(width: SidebarGeometry.clamp(width.css).z).parity("sidebar.column")
    }
}

/// Sidebar of the Code tab: sections, membership, order, pins and folds come from Claude.app's
/// own state (see sidebar.rs in the daemon); rows, header and menus follow docs/re/04.
struct SidebarView: View {
    @Environment(AppState.self) var state
    var isPeekOverlay: Bool = false
    @State private var showAccountMenu = false

    var body: some View {
        VStack(spacing: 0) {
            // Top bar (exact Screenshot 2 layout): [sidebar ⌘B] < > ... [New] [</>]
            if !isPeekOverlay {
                HStack(spacing: 0) {
                    TitleNavCluster()
                    Spacer(minLength: 8.z)
                    SidebarTitleActions()
                }
                .titleRowLeading()
                .padding(.trailing, 8.z)
                // Anchored at the leading edge: content that does not fit runs off the trailing
                // edge (as Claude.app's shrink-0 flex row does), never back over the window buttons.
                .frame(minWidth: SidebarGeometry.titleRowWidth.z, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 44.z)
                .clipped()
            } else {
                // Compact floating peek header: Pin sidebar + Search + New session
                HStack(spacing: 6.z) {
                    Button(action: {
                        withAnimation(ClaudeMotion.panel) {
                            state.isPeekingSidebar = false
                            state.showSidebar = true
                        }
                    }) {
                        HStack(spacing: 5.z) {
                            ClaudeIcon(glyph: .pin, px: 12, fallback: "pin")
                            Text("Pin sidebar")
                                .font(.claude(.caption, weight: .medium))
                        }
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.horizontal, 8.z)
                        .padding(.vertical, 4.z)
                        .background(ClaudeTheme.bgHover.opacity(0.65))
                        .clipShape(RoundedRectangle(cornerRadius: 6.z))
                    }
                    .buttonStyle(.claudeGhost)

                    Spacer()

                    Button(action: {
                        state.isPeekingSidebar = false
                        state.openNewTab()
                    }) {
                        ClaudeIcon(glyph: .create, px: 16, fallback: "square.and.pencil")
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .frame(width: 28.z, height: 28.z)
                    }
                    .buttonStyle(.claudeGhost)
                    .claudeTooltip("New session")
                }
                .frame(height: 38.z)
                .padding(.horizontal, 10.z)
            }

            // Session tree: blocks (Pinned, user sections, Recents) in Claude.app's order, drawn by
            // AppKit (SidebarAppKit.swift): recycled row views, hover as a layer colour.
            SidebarListView()

            Rectangle()
                .fill(ClaudeTheme.borderSubtle)
                .frame(height: 1)

            // Bottom Account Footer (1:1 Screenshot 2: Avatar initial + "Name · Plan" + chevron popover)
            Button(action: { showAccountMenu.toggle() }) {
                HStack(spacing: 9.z) {
                    ZStack {
                        Circle()
                            .fill(ClaudeAvatar.fill(for: state.accountDisplayName))
                            .frame(width: 24.z, height: 24.z)
                        Text(String(state.accountDisplayName.prefix(1)).uppercased())
                            .font(.claude(.caption, weight: .bold))
                            .foregroundStyle(ClaudeAvatar.ink)
                    }

                    Text("\(state.accountDisplayName) · \(state.accountPlanShort)")
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)

                    Spacer()

                    ClaudeSymbol("chevron.down", px: 12)
                        .font(.claude(.micro, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .padding(.horizontal, 12.z)
                .frame(height: 46.z)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.claudeGhost)
            .popover(isPresented: $showAccountMenu, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 2.z) {
                    if let email = state.daemonInfo?.accountEmail, !email.isEmpty {
                        Text(email)
                            .font(.claude(.caption))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 10.z)
                            .padding(.top, 4.z)
                            .padding(.bottom, 4.z)
                    }

                    accountMenuRow(icon: "gearshape", title: "Settings", shortcut: "⌘,") {
                        showAccountMenu = false
                        state.showSettingsSheet = true
                    }
                    accountMenuRow(icon: "keyboard", title: "Keyboard shortcuts", shortcut: "⌘/") {
                        showAccountMenu = false
                        state.showShortcutsSheet = true
                    }

                    Divider().padding(.vertical, 4.z)

                    HStack(spacing: 4.z) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            Button(action: { state.appearanceMode = mode }) {
                                HStack(spacing: 4.z) {
                                    ClaudeSymbol(mode.icon, px: 12)
                                        .font(.claude(.caption))
                                    Text(mode.label)
                                        .font(.claude(.caption, weight: state.appearanceMode == mode ? .semibold : .regular))
                                }
                                .foregroundStyle(state.appearanceMode == mode ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5.z)
                                .background(state.appearanceMode == mode ? ClaudeTheme.bgHover : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 6.z))
                            }
                            .buttonStyle(.claudeGhost)
                        }
                    }
                    .padding(.horizontal, 6.z)

                    Divider().padding(.vertical, 4.z)

                    accountMenuRow(icon: "folder.badge.plus", title: "Open Folder…", shortcut: "⌘O") {
                        showAccountMenu = false
                        state.pickFolderForNewTab()
                    }
                    accountMenuRow(icon: "folder.badge.gearshape", title: "New Section…", shortcut: "") {
                        showAccountMenu = false
                        state.newSectionDraft = ""
                        state.showNewSectionSheet = true
                    }
                    accountMenuRow(
                        icon: "archivebox",
                        title: state.showArchived ? "Hide Archived" : "Show Archived",
                        shortcut: ""
                    ) {
                        showAccountMenu = false
                        state.showArchived.toggle()
                        Task { await state.refreshSessionsList() }
                    }
                    accountMenuRow(icon: "arrow.clockwise", title: "Refresh Sessions", shortcut: "⌘R") {
                        showAccountMenu = false
                        Task { await state.refreshSessionsList() }
                    }
                    accountMenuRow(icon: "moon.zzz", title: "Hibernate Idle Workers", shortcut: "") {
                        showAccountMenu = false
                        state.hibernateAllIdleWorkers()
                    }

                    if let info = state.daemonInfo {
                        Divider().padding(.vertical, 4.z)
                        Text("Claude Code v\(info.claudeVersion ?? "?") · \(info.activeWorkers) warm")
                            .font(.claude(.caption, mono: true))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .padding(.horizontal, 10.z)
                            .padding(.bottom, 4.z)
                    }
                }
                .padding(7.z)
                .frame(width: 248.z)
                .tooltipRoot()
            }
        }
        .background(ClaudeTheme.bgSidebar)
        .onAppear {
            if !isPeekOverlay { SidebarTestHooks.run(state: state) }
        }
        .overlay(alignment: .trailing) {
            if !isPeekOverlay { SidebarResizeHandle() }
        }
    }

    private func accountMenuRow(icon: String, title: String, shortcut: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8.z) {
                ClaudeSymbol(icon, px: 14)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(width: 16.z)
                Text(title)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                if !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.7))
                }
            }
            .padding(.horizontal, 10.z)
            .padding(.vertical, 6.z)
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
    }
}

/// The "Open in" editors, as Claude.app lists them (main `wc` in index.chunk-DR6: VS Code,
/// Cursor, Zed, Windsurf, Xcode), shown only when installed. Installed means the app registered
/// the editor's URL scheme, the same test the original uses.
@MainActor
enum OpenInTargets {
    struct Editor: Identifiable {
        let name: String
        let app: URL
        var id: String { name }
    }

    private static let known: [(name: String, schemes: [String])] = [
        ("VS Code", ["vscode", "vscode-insiders"]),
        ("Cursor", ["cursor"]),
        ("Zed", ["zed"]),
        ("Windsurf", ["windsurf"]),
        ("Xcode", ["xcode"]),
    ]

    static let editors: [Editor] = known.compactMap { k in
        for scheme in k.schemes {
            if let u = URL(string: "\(scheme)://"), let app = NSWorkspace.shared.urlForApplication(toOpen: u) {
                return Editor(name: k.name, app: app)
            }
        }
        return nil
    }
}

/// Test-only hooks for test copies (env vars); the owner's launches never set them.
@MainActor
enum SidebarTestHooks {
    static func run(state: AppState) {
        let env = ProcessInfo.processInfo.environment
        if let dx = env["CLAUDE_NATIVE_TEST_SIDEBAR_DX"].flatMap(Double.init) {
            SidebarWidth.shared.drag(to: SidebarWidth.shared.css + CGFloat(dx))
        }
        guard let out = env["CLAUDE_NATIVE_TEST_DRAG_BENCH"] else { return }
        // Drag 304 -> 420 -> 200 in 240 steps; each tick forces layout and drawing and records
        // the main-thread time. "legacy" also publishes an AppState change per tick, which is
        // what the old design did (every AppState observer re-evaluated its body).
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            var lines: [String] = []
            for mode in ["isolated", "legacy"] {
                var times: [Double] = []
                for i in 0..<240 {
                    let w = 304 + 116 * sin(Double(i) / 240 * .pi * 2) * 0.9
                    let t0 = CACurrentMediaTime()
                    SidebarWidth.shared.drag(to: CGFloat(w))
                    if mode == "legacy" { state.sidebarRevision &+= 1 }
                    if let win = NSApp.windows.first(where: { $0.styleMask.contains(.titled) }) {
                        win.contentView?.layoutSubtreeIfNeeded()
                        win.contentView?.displayIfNeeded()
                    }
                    times.append((CACurrentMediaTime() - t0) * 1000)
                    try? await Task.sleep(nanoseconds: 8_000_000)
                }
                times.sort()
                let mean = times.reduce(0, +) / Double(times.count)
                lines.append(String(format: "%@ mean %.2f ms p50 %.2f p95 %.2f max %.2f", mode, mean, times[times.count / 2], times[Int(Double(times.count) * 0.95)], times.last ?? 0))
            }
            try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Resize handle

/// Drag handle on the trailing edge of the sidebar. Width changes while dragging are not
/// animated (Claude.app only transitions the width on open and close).
struct SidebarResizeHandle: View {
    @State private var startWidth: CGFloat? = nil

    var body: some View {
        Color.clear
            .frame(width: 8.z)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { g in
                        let start = startWidth ?? SidebarWidth.shared.css
                        startWidth = start
                        SidebarWidth.shared.drag(to: start + g.translation.width / UIZoom.factor)
                    }
                    .onEnded { _ in
                        startWidth = nil
                        SidebarWidth.shared.commit()
                    }
            )
            .accessibilityLabel("Resize sidebar")
    }
}

/// Claude.app `[data-cds=Avatar]`: a solid fill from the categorical palette picked by the name,
/// text `gray-0` at 90% (the `text-gray-0/90` of the 450 fills), no gradient.
enum ClaudeAvatar {
    static let ink = Color(nsColor: DT.C.cdsGray0NS).opacity(0.9)
    static func fill(for name: String) -> Color {
        let palette = [DT.C.cdsChartCategorical1, DT.C.cdsChartCategorical2, DT.C.cdsChartCategorical3,
                       DT.C.cdsChartCategorical5, DT.C.cdsChartCategorical6]
        // djb2: stable across launches, unlike Hasher.
        let h = name.unicodeScalars.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1.value) }
        return palette[Int(h % UInt64(palette.count))]
    }
}
