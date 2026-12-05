import AppKit
import Combine
import SwiftUI

// MARK: - The centre column's header in AppKit
//
// Why (2026-12-04, docs/perf/appkit-header.md): the header was a SwiftUI tree in one hosting view.
// Its hover never reached the test pointer (so no check could see it), its hit test answered with the
// hosting view instead of the button, and each seam with the AppKit shell needed its own bridge (the
// height went out through ShellMetrics, tooltips through the window layer). This is the same header
// drawn by AppKit with the shared controls (CButton, CIconButton, CLabel): one hover, one tooltip
// system, real buttons in the accessibility tree. The behaviour contract's header images
// (tools/ax/contract.py `header`) were taken from the SwiftUI header before the port.

/// What the header shows; it lays out again only when this changes.
private struct HeaderModel: Equatable {
    struct Crumb: Equatable {
        let sessionId: String
        let title: String
        let project: String
        let isParent: Bool
        let running: Bool
        let unread: Bool
        let active: Bool
    }
    struct Tab: Equatable {
        enum Mark: Equatable { case none, needsInput, running, unread }
        let id: String
        let title: String
        let active: Bool
        let shortcut: Int?
        let mark: Mark
    }
    var sidebar = true
    var peeking = false
    var canBack = false
    var canForward = false
    var title: String?
    var renaming = false
    var envOn = false
    var drawerOn = false
    var disconnected: String?
    var crumbs: [Crumb] = []
    var tabs: [Tab] = []
}

@MainActor
final class HeaderBarView: CView {
    private weak var state: AppState?
    private var model = HeaderModel()
    private var cancellables = Set<AnyCancellable>()

    // Title row
    private let toggle = CIconButton(glyph: .sidebar, fallback: "sidebar.left", label: "Hide sidebar", px: 20,
                                     side: DT.L.cdsHControlSm, radius: 7.z)
    private let back = CIconButton(glyph: .caretLeft, fallback: "chevron.left", label: "Back", px: 20,
                                   side: DT.L.cdsHControlSm, radius: 7.z)
    private let forward = CIconButton(glyph: .caretRight, fallback: "chevron.right", label: "Forward", px: 20,
                                      side: DT.L.cdsHControlSm, radius: 7.z)
    private let titleButton = CButton()
    private let titleLabel = CLabel("", role: .prose, weight: 400, color: DT.C.cdsTextPrimaryNS)
    private let caret = CIcon(glyph: .caretDown, px: 16, fallback: "chevron.down", color: DT.C.cdsTextPrimaryNS)
    private var renameField: HeaderRenameField?
    private let share = CIconButton(glyph: .share, fallback: "square.and.arrow.up", label: "Share", px: 16, side: 28.z, radius: DT.L.cdsRadius)
    private let envButton = CIconButton(glyph: .listBullet, fallback: "list.bullet", label: "Show environment", px: 16, side: 28.z, radius: 7.z)
    private let drawerButton = CIconButton(glyph: .sidebarRight, fallback: "sidebar.right", label: "Show side panel", px: 16, side: 28.z, radius: 7.z)
    private let rowLine = CView()
    private var probe: ProbeNSView?

    // Banner, breadcrumbs, tabs
    private let banner = HeaderBanner()
    private let crumbs = HeaderStrip(height: 28.z)
    private let crumbsLine = CView()
    private let tabStrip = HeaderStrip(height: 32.z)
    private let tabsLine = CView()
    private var pills: [String: TabPillView] = [:]
    private let addTab = CIconButton(glyph: .add, fallback: "plus", label: "Add", px: 16, side: 22.z, radius: DT.L.cdsRadius)

    init(state: AppState) {
        self.state = state
        super.init(frame: .zero)
        fill = ClaudeTheme.bg100NS
        for b in [toggle, back, forward] { b.style = .title }
        toggle.onClick = { [weak self] in
            guard let state = self?.state else { return }
            withAnimation(ClaudeMotion.panel) {
                state.isPeekingSidebar = false
                state.showSidebar.toggle()
            }
        }
        toggle.onHover = { [weak self] on in
            guard let state = self?.state, !state.showSidebar else { return }
            state.setHoveringSidebarTrigger(on)
        }
        back.onClick = { [weak self] in self?.state?.navigateBack() }
        forward.onClick = { [weak self] in self?.state?.navigateForward() }
        back.tip = CTip(text: "Back", shortcut: "⌘[")
        forward.tip = CTip(text: "Forward", shortcut: "⌘]")

        titleButton.style = .trigger
        titleButton.radius = DT.L.cdsRadius
        titleButton.addSubview(titleLabel)
        titleButton.addSubview(caret)
        titleButton.onClick = { [weak self] in self?.showTitleMenu() }
        for b in [share, envButton, drawerButton, addTab] { b.quiet = false }
        share.tip = CTip(text: "Share")
        share.onClick = { [weak self] in self?.showShareMenu() }
        envButton.onClick = { [weak self] in self?.state?.toggleEnvironmentPanel() }
        drawerButton.onClick = { [weak self] in self?.state?.toggleWorkspaceDrawer() }
        rowLine.fill = ClaudeTheme.borderSubtleNS
        crumbsLine.fill = ClaudeTheme.borderSubtleNS
        tabsLine.fill = ClaudeTheme.borderSubtleNS
        addTab.style = .ghost
        addTab.onClick = { [weak self] in self?.state?.openNewTab() }
        banner.onReconnect = { [weak self] in
            guard let state = self?.state else { return }
            Task { await state.connect() }
        }
        for v in [toggle, back, forward, titleButton, share, envButton, drawerButton, rowLine, banner, crumbs, crumbsLine,
                  tabStrip, tabsLine] as [NSView] { addSubview(v) }
        tabStrip.content.addSubview(addTab)
        probe = ProbeNSView.attach("chrome.header", to: self)

        Observe.values({ [weak self] in self?.read() ?? HeaderModel() }) { [weak self] m in self?.apply(m) }
        WindowChrome.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.needsLayout = true }
        }.store(in: &cancellables)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: model

    private func read() -> HeaderModel {
        guard let state else { return HeaderModel() }
        var m = HeaderModel()
        m.sidebar = state.showSidebar
        m.peeking = !state.showSidebar && state.isPeekingSidebar
        m.canBack = state.canGoBack
        m.canForward = state.canGoForward
        m.envOn = state.showEnvironmentPanel
        m.drawerOn = state.showWorkspaceDrawer
        if let tab = state.activeTab {
            m.title = tab.title
            m.renaming = state.renameTargetSessionId != nil && state.renameTargetSessionId == tab.sessionId
        }
        if !state.isConnected, let err = state.connectionError { m.disconnected = err }
        let bc = state.activeBreadcrumbs
        if bc.count > 1 && ShellMetrics.shared.windowWidth >= 900.z {
            m.crumbs = bc.map { c in
                let s = state.sessionSummary(c.sessionId)
                return .init(sessionId: c.sessionId, title: c.title, project: c.projectName, isParent: c.isParent,
                             running: s?.status == .running, unread: s?.isUnread == true,
                             active: state.activeTab?.sessionId == c.sessionId)
            }
        }
        if state.tabs.count > 1 {
            m.tabs = state.tabs.enumerated().map { i, t in
                let mark: HeaderModel.Tab.Mark = !t.pendingPermissions.isEmpty ? .needsInput
                    : (t.status == .running || t.status == .starting) ? .running
                    : t.hasUnreadCompletion ? .unread : .none
                return .init(id: t.id, title: t.title, active: state.activeTabId == t.id, shortcut: i < 9 ? i + 1 : nil, mark: mark)
            }
        }
        return m
    }

    private func apply(_ m: HeaderModel) {
        guard m != model || pills.isEmpty && !m.tabs.isEmpty else { return }
        let old = model
        model = m
        toggle.label = m.sidebar ? "Hide sidebar" : "Show sidebar"
        toggle.tip = CTip(text: toggle.label, shortcut: "⌘B")
        toggle.isActive = m.peeking
        back.isEnabled = m.canBack
        forward.isEnabled = m.canForward
        titleLabel.text = m.title ?? ""
        envButton.isActive = m.envOn
        envButton.label = m.envOn ? "Hide environment" : "Show environment"
        envButton.tip = CTip(text: envButton.label)
        drawerButton.isActive = m.drawerOn
        drawerButton.label = m.drawerOn ? "Hide side panel" : "Show side panel"
        drawerButton.tip = CTip(text: drawerButton.label, shortcut: "⌘.")
        for b in [envButton, drawerButton] { b.refreshTip() }
        toggle.refreshTip()
        banner.message = m.disconnected
        if m.crumbs != old.crumbs { buildCrumbs(m.crumbs) }
        if m.tabs != old.tabs { updateTabs(m.tabs) }
        if m.renaming != old.renaming { setRenaming(m.renaming) }
        needsLayout = true
    }

    // MARK: layout

    override func layout() {
        super.layout()
        let W = bounds.width
        let row = 44.z
        let m = model
        let hasTab = m.title != nil
        let chrome = WindowChrome.shared
        let navShown = !m.sidebar
        for b in [toggle, back, forward] { b.isHidden = !navShown }
        var x: CGFloat = m.sidebar ? 14.z : 0
        if navShown {
            x = chrome.isFullScreen ? 13.z : chrome.spacer + 12.z
            for b in [toggle, back, forward] {
                b.frame = NSRect(x: x, y: centred(row, b.side), width: b.side, height: b.side)
                x += b.side + 2.z
            }
            x += 6.z - 2.z
        }
        // Right cluster: share, environment, side panel.
        var r = W - 14.z
        for b in [drawerButton, envButton, share] {
            b.isHidden = !hasTab
            guard hasTab else { continue }
            r -= b.side
            b.frame = NSRect(x: r, y: centred(row, b.side), width: b.side, height: b.side)
            r -= 6.z
        }
        // The title takes what is left, truncating its text.
        titleButton.isHidden = !hasTab || m.renaming
        if hasTab {
            let pad = 8.z, gap = 10.z, caretSide = 16.z
            let room = max(0, r - 8.z - x)
            let natural = pad + titleLabel.size.width + gap + caretSide + pad
            let w = min(natural, room)
            let h = DT.L.cdsHControlSm
            titleButton.frame = NSRect(x: x, y: centred(row, h), width: w, height: h)
            let lw = max(0, w - pad - gap - caretSide - pad)
            titleLabel.frame = NSRect(x: pad, y: centred(h, titleLabel.lineHeight), width: lw, height: titleLabel.size.height)
            caret.frame = NSRect(x: pad + lw + gap, y: centred(h, caretSide), width: caretSide, height: caretSide)
            if let f = renameField {
                let fw = min(420.z, max(w, 240.z), room)
                f.frame = NSRect(x: x, y: centred(row, h), width: fw, height: h)
            }
        }
        probe?.frame = NSRect(x: 0, y: 0, width: W, height: row)
        var y = row
        rowLine.frame = NSRect(x: 0, y: y, width: W, height: 1)
        y += 1
        banner.isHidden = m.disconnected == nil
        if m.disconnected != nil {
            let h = banner.naturalHeight
            banner.frame = NSRect(x: 0, y: y, width: W, height: h)
            y += h
        }
        let showCrumbs = !m.crumbs.isEmpty
        crumbs.isHidden = !showCrumbs
        crumbsLine.isHidden = !showCrumbs
        if showCrumbs {
            crumbs.frame = NSRect(x: 0, y: y, width: W, height: crumbs.height)
            y += crumbs.height
            crumbsLine.frame = NSRect(x: 0, y: y, width: W, height: 1)
            y += 1
        }
        let showTabs = !m.tabs.isEmpty
        tabStrip.isHidden = !showTabs
        tabsLine.isHidden = !showTabs
        if showTabs {
            tabStrip.frame = NSRect(x: 0, y: y, width: W, height: tabStrip.height)
            layoutTabs()
            y += tabStrip.height
            tabsLine.frame = NSRect(x: 0, y: y, width: W, height: 1)
            y += 1
        }
        if abs(ShellMetrics.shared.headerHeight - y) > 0.25 {
            let h = y
            DispatchQueue.main.async { ShellMetrics.shared.headerHeight = h }
        }
    }

    // MARK: breadcrumbs

    private func buildCrumbs(_ list: [HeaderModel.Crumb]) {
        crumbs.content.subviews.forEach { $0.removeFromSuperview() }
        guard !list.isEmpty else { return }
        let h = crumbs.height
        var x = 14.z
        let lead = CIcon(glyph: .gitFork, px: 14, fallback: "arrow.triangle.branch",
                         color: ClaudeTheme.textSecondaryNS.faded(0.65))
        lead.frame = NSRect(x: x, y: centred(h, lead.side), width: lead.side, height: lead.side)
        crumbs.content.addSubview(lead)
        x += lead.side + 2.z + 4.z
        for (i, c) in list.enumerated() {
            if i > 0 {
                let chev = CIcon(glyph: .caretRight, px: 12, fallback: "chevron.right", color: ClaudeTheme.textSecondaryNS.faded(0.45))
                chev.frame = NSRect(x: x, y: centred(h, chev.side), width: chev.side, height: chev.side)
                crumbs.content.addSubview(chev)
                x += chev.side + 4.z
            }
            let b = CrumbView(c)
            b.onClick = { [weak self] in
                guard let state = self?.state, let s = state.sessionSummary(c.sessionId) else { return }
                state.openSession(s)
            }
            let s = b.naturalSize
            b.frame = NSRect(x: x, y: centred(h, s.height), width: s.width, height: s.height)
            crumbs.content.addSubview(b)
            x += s.width + 4.z
        }
        crumbs.contentWidth = x - 4.z + 14.z
    }

    // MARK: tabs

    private func updateTabs(_ list: [HeaderModel.Tab]) {
        let ids = Set(list.map(\.id))
        for (id, p) in pills where !ids.contains(id) { p.removeFromSuperview(); pills[id] = nil }
        for t in list {
            let p = pills[t.id] ?? {
                let v = TabPillView()
                v.onSelect = { [weak self] in self?.state?.selectTab(id: t.id) }
                v.onClose = { [weak self] in self?.state?.closeTab(id: t.id) }
                tabStrip.content.addSubview(v)
                pills[t.id] = v
                return v
            }()
            p.tab = t
        }
    }

    private func layoutTabs() {
        let h = tabStrip.height
        var x = 14.z
        for t in model.tabs {
            guard let p = pills[t.id] else { continue }
            let s = p.naturalSize
            p.frame = NSRect(x: x, y: centred(h, s.height), width: s.width, height: s.height)
            x += s.width + 4.z
        }
        addTab.frame = NSRect(x: x, y: centred(h, addTab.side), width: addTab.side, height: addTab.side)
        tabStrip.contentWidth = x + addTab.side + 14.z
    }

    // MARK: rename

    private func setRenaming(_ on: Bool) {
        renameField?.removeFromSuperview()
        renameField = nil
        guard on, let state else { return }
        let f = HeaderRenameField(state: state)
        addSubview(f)
        renameField = f
        needsLayout = true
        layoutSubtreeIfNeeded()
        f.focus()
    }

    // MARK: menus

    private func showTitleMenu() {
        guard let state, let tab = state.activeTab else { return }
        let sum = state.activeSessionSummary
        let menu = NSMenu()
        let open = NSMenu()
        open.add("Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: tab.cwd) }
        open.add("Terminal") { openInApp("Terminal", path: tab.cwd) }
        open.add("Cursor") { openInApp("Cursor", path: tab.cwd) }
        open.add("VS Code") { openInApp("Visual Studio Code", path: tab.cwd) }
        open.addItem(.separator())
        open.add("Copy Folder Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(tab.cwd, forType: .string)
        }
        menu.addSubmenu("Open in", open)
        menu.addItem(.separator())
        if let sid = tab.sessionId {
            let pinned = sum?.isPinned ?? false, unread = sum?.isUnread ?? false
            menu.add(pinned ? "Unpin" : "Pin") { state.updateMeta(sessionId: sid, projectId: tab.projectId, pinned: !pinned) }
            menu.add(unread ? "Mark as read" : "Mark as unread") { state.updateMeta(sessionId: sid, projectId: tab.projectId, unread: !unread) }
            menu.add("Rename\u{2026}") { state.startRename(sessionId: sid, projectId: tab.projectId, currentTitle: tab.title) }
            menu.add("Fork") { state.forkActiveSession() }
        }
        menu.add("Share (Copy Markdown)") { state.copyTranscriptMarkdown() }
        if tab.sessionId != nil { menu.add("Export\u{2026}") { state.exportActiveConversation() } }
        menu.addItem(.separator())
        if let sid = tab.sessionId {
            let move = NSMenu()
            move.add("None (Top)") { state.updateMeta(sessionId: sid, projectId: tab.projectId, section: "") }
            move.addItem(.separator())
            for sec in state.sections {
                move.add(sec, checked: sum?.section == sec) { state.updateMeta(sessionId: sid, projectId: tab.projectId, section: sec) }
            }
            move.addItem(.separator())
            move.add("New section\u{2026}") {
                state.newSectionDraft = ""
                state.showNewSectionSheet = true
            }
            menu.addSubmenu("Move to section", move)
        }
        let view = NSMenu()
        for mode in TranscriptViewMode.allCases {
            view.add(mode.rawValue, checked: state.transcriptViewMode == mode) { state.transcriptViewMode = mode }
        }
        menu.addSubmenu("Transcript view", view)
        menu.addItem(.separator())
        menu.add("Keep computer awake", checked: state.keepComputerAwake) { state.keepComputerAwake.toggle() }
        if tab.status == .idle { menu.add("Hibernate worker (0 MB)") { state.hibernateActiveTab() } }
        if let sid = tab.sessionId {
            menu.addItem(.separator())
            menu.add("Archive") { state.updateMeta(sessionId: sid, projectId: tab.projectId, archived: true) }
            menu.add("Delete") { state.deleteActiveSession() }
        }
        pop(menu, under: titleButton)
    }

    private func showShareMenu() {
        guard let state, let tab = state.activeTab else { return }
        let menu = NSMenu()
        // Remote Control, where Claude.app keeps it (Share): the phone continues this session.
        if let sid = tab.sessionId {
            let rc = state.remoteControl[sid]
            let on = state.remoteControlOn(sessionId: sid)
            menu.add(on ? "Turn off Remote Control" : "Turn on Remote Control") { state.setRemoteControl(tabId: tab.id, on: !on) }
            if on, let url = rc?.url {
                menu.add("Copy Remote Control Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                }
                menu.add("Open on claude.ai") { if let u = URL(string: url) { NSWorkspace.shared.open(u) } }
            }
            if let h = state.holders[sid] {
                menu.add(h.holder.busy ? "Take Over Now (stops \(h.holder.appName))" : "Take Over Here") {
                    state.takeOver(tabId: tab.id, force: h.holder.busy)
                }
            }
            menu.addItem(.separator())
        }
        menu.add("Copy Markdown Transcript") { state.copyTranscriptMarkdown() }
        menu.addItem(.separator())
        menu.add("Open in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: tab.cwd) }
        menu.add("Open in Terminal") { openInApp("Terminal", path: tab.cwd) }
        menu.add("Open in Cursor") { openInApp("Cursor", path: tab.cwd) }
        menu.add("Open in VS Code") { openInApp("Visual Studio Code", path: tab.cwd) }
        if let sid = tab.sessionId {
            menu.addItem(.separator())
            menu.add("Copy Session ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sid, forType: .string)
            }
        }
        pop(menu, under: share)
    }

    private func pop(_ menu: NSMenu, under b: NSView) {
        TooltipCenter.shared.dismissAll()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4.z), in: b)
    }
}

/// Where a box of `inner` starts to be centred in `outer`, on the device pixel grid as SwiftUI places
/// it (rounded, not floored: a 30.7 pt button in a 48.2 pt row sits at 9, not 8).
func centred(_ outer: CGFloat, _ inner: CGFloat) -> CGFloat {
    let s = NSScreen.main?.backingScaleFactor ?? 2
    return ((outer - inner) / 2 * s).rounded() / s
}

private func openInApp(_ appName: String, path: String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-a", appName, path]
    try? proc.run()
}

// MARK: - Colours

extension NSColor {
    /// SwiftUI's `.opacity(k)`: multiplies the colour's own alpha, in whatever appearance it is drawn.
    /// `withAlphaComponent` replaces the alpha instead, so a translucent token (the ghost hover fill)
    /// at 0.6 turned into a near-opaque light grey (the tab pill's hover, 2026-12-04).
    func faded(_ k: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var c = self
            appearance.performAsCurrentDrawingAppearance { c = self.usingColorSpace(.sRGB) ?? self }
            return c.withAlphaComponent(c.alphaComponent * k)
        }
    }
}

// MARK: - Menus with closures

private final class MenuRun: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

extension NSMenu {
    /// An item that runs a closure (kept alive by the item).
    @discardableResult
    func add(_ title: String, checked: Bool = false, _ run: @escaping () -> Void) -> NSMenuItem {
        let r = MenuRun(run)
        let item = NSMenuItem(title: title, action: #selector(MenuRun.fire), keyEquivalent: "")
        item.target = r
        item.representedObject = r
        item.state = checked ? .on : .off
        addItem(item)
        return item
    }

    func addSubmenu(_ title: String, _ sub: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        sub.title = title
        item.submenu = sub
        addItem(item)
    }
}

// MARK: - Parts

/// A horizontally scrolling strip (breadcrumbs, tabs) without a visible scroller.
@MainActor
final class HeaderStrip: CView {
    let height: CGFloat
    let content = CView()
    private let scroll = NSScrollView()
    var contentWidth: CGFloat = 0 { didSet { needsLayout = true } }

    init(height: CGFloat) {
        self.height = height
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none
        scroll.documentView = content
        addSubview(scroll)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        content.frame = NSRect(x: 0, y: 0, width: max(bounds.width, contentWidth), height: bounds.height)
    }
}

/// "Daemon disconnected" with a Reconnect button.
@MainActor
final class HeaderBanner: CView {
    private let icon = CIcon(glyph: .lightningSlashFilled, px: 16, fallback: "bolt.slash.fill", color: ClaudeTheme.dangerNS)
    private let text = CLabel("", role: .footnote, color: ClaudeTheme.textPrimaryNS)
    private let button = NSButton(title: "Reconnect", target: nil, action: nil)
    var onReconnect: (() -> Void)?
    var message: String? { didSet { text.text = message.map { "Daemon disconnected: \($0)" } ?? "" } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = ClaudeTheme.dangerNS.faded(0.12)
        button.bezelStyle = .rounded
        button.controlSize = .mini
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .mini))
        button.target = self
        button.action = #selector(reconnect)
        for v in [icon, text, button] as [NSView] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func reconnect() { onReconnect?() }

    var naturalHeight: CGFloat { max(text.size.height, button.fittingSize.height, icon.side) + 14.z }

    override func layout() {
        super.layout()
        let h = bounds.height
        var x = 16.z
        icon.frame = NSRect(x: x, y: centred(h, icon.side), width: icon.side, height: icon.side)
        x += icon.side + 10.z
        let bs = button.fittingSize
        button.frame = NSRect(x: bounds.width - 16.z - bs.width, y: centred(h, bs.height), width: bs.width, height: bs.height)
        text.frame = NSRect(x: x, y: centred(h, text.lineHeight), width: max(0, button.frame.minX - 10.z - x), height: text.size.height)
    }
}

/// One crumb of the fork chain: a mark, the title (bold when it is this session), a tooltip.
@MainActor
private final class CrumbView: CButton {
    private let label: CLabel
    private var mark: NSView?

    init(_ c: HeaderModel.Crumb) {
        label = CLabel(c.title, role: .caption, weight: c.active ? 600 : nil,
                       color: c.active ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textSecondaryNS)
        super.init(frame: .zero)
        style = .ghost
        radius = 6.z
        if c.active { baseFill = ClaudeTheme.bg000NS; border = ClaudeTheme.borderSubtleNS }
        if c.isParent {
            mark = CIcon(glyph: .gitFork, px: 12, fallback: "arrow.triangle.branch", color: ClaudeTheme.planAccentNS)
        } else if c.running || c.unread {
            let d = CView()
            d.fill = c.running ? ClaudeTheme.accentNS : DT.C.cdsTextWarningNS
            d.radius = 2.75.z
            mark = d
        }
        if let mark { addSubview(mark) }
        addSubview(label)
        tip = CTip(text: "\(c.title) · \(c.project)")
    }
    required init?(coder: NSCoder) { fatalError() }

    private var markSide: CGFloat { (mark as? CIcon)?.side ?? (mark == nil ? 0 : 5.5.z) }
    private var labelWidth: CGFloat { min(label.size.width, 170.z) }

    var naturalSize: NSSize {
        let inner = (mark == nil ? 0 : markSide + 5.z) + labelWidth
        return NSSize(width: ceil(inner + 14.z), height: ceil(max(label.size.height, markSide) + 6.z))
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        var x = 7.z
        if let mark {
            mark.frame = NSRect(x: x, y: centred(h, markSide), width: markSide, height: markSide)
            x += markSide + 5.z
        }
        label.frame = NSRect(x: x, y: centred(h, label.lineHeight), width: labelWidth, height: label.size.height)
    }
}

/// A tab of the strip: its state mark, the title, then the close button on hover or when active, else
/// its ⌘ number.
@MainActor
private final class TabPillView: CButton {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    private let label = CLabel("", role: .footnote, color: ClaudeTheme.textSecondaryNS)
    private let number = CLabel("", role: .micro, mono: true, color: ClaudeTheme.textSecondaryNS.faded(0.55))
    private let close = CIconButton(glyph: .x, fallback: "xmark", label: "Close", px: 12, side: 14.z, radius: DT.L.cdsRadius)
    private var mark: NSView?

    var tab: HeaderModel.Tab? { didSet { if tab != oldValue { configure() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        style = .ghost
        showsHover = false
        radius = 7.z
        borderWidth = 1
        close.style = .ghost
        close.onClick = { [weak self] in self?.onClose?() }
        onClick = { [weak self] in self?.onSelect?() }
        onHover = { [weak self] _ in self?.restyle() }
        for v in [label, number, close] as [NSView] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func configure() {
        guard let t = tab else { return }
        label.text = t.title
        label.font = CFont.role(.footnote, weight: t.active ? 600 : nil)
        number.text = t.shortcut.map { "⌘\($0)" } ?? ""
        mark?.removeFromSuperview()
        mark = nil
        switch t.mark {
        case .none: break
        case .needsInput, .unread:
            let d = CView()
            d.fill = t.mark == .needsInput ? DT.C.cdsTextWarningNS : ClaudeTheme.accentNS
            d.radius = 3.z
            mark = d
        case .running:
            mark = CStarburst(size: 10.z, color: ClaudeTheme.accentNS)
        }
        if let mark { addSubview(mark) }
        setAccessibilityLabel(t.title)
        restyle()
        superview?.superview?.superview?.needsLayout = true
    }

    private func restyle() {
        guard let t = tab else { return }
        label.color = t.active ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textSecondaryNS
        baseFill = t.active ? ClaudeTheme.bg000NS : (hovering ? ClaudeTheme.bg300NS.faded(0.6) : nil)
        border = t.active ? ClaudeTheme.borderSubtleNS : nil
        let closeShown = hovering || t.active
        close.isHidden = !closeShown
        number.isHidden = closeShown || t.shortcut == nil
        needsLayout = true
    }

    private var markSide: CGFloat {
        guard let t = tab else { return 0 }
        switch t.mark { case .none: return 0; case .running: return 10.z; default: return 6.z }
    }
    private var labelWidth: CGFloat { min(label.size.width, 160.z) }
    private var trailWidth: CGFloat {
        let n = number.size.width
        return tab?.shortcut == nil ? 14.z : max(14.z, n)
    }

    var naturalSize: NSSize {
        let inner = (markSide > 0 ? markSide + 6.z : 0) + labelWidth + 6.z + (closeShownNow ? 14.z : (tab?.shortcut == nil ? 0 : number.size.width))
        return NSSize(width: ceil(inner + 18.z), height: ceil(max(label.size.height, 14.z) + 8.z))
    }
    private var closeShownNow: Bool { hovering || tab?.active == true }

    override func layout() {
        super.layout()
        let h = bounds.height
        var x = 9.z
        if let mark {
            mark.frame = NSRect(x: x, y: centred(h, markSide), width: markSide, height: markSide)
            x += markSide + 6.z
        }
        label.frame = NSRect(x: x, y: centred(h, label.lineHeight), width: labelWidth, height: label.size.height)
        x += labelWidth + 6.z
        close.frame = NSRect(x: x, y: centred(h, 14.z), width: 14.z, height: 14.z)
        number.frame = NSRect(x: x, y: centred(h, number.lineHeight), width: number.size.width, height: number.size.height)
    }
}

/// The ten-ray Claude starburst, spinning (`ClaudeStarburst(spinning: true)`).
@MainActor
final class CStarburst: CView {
    private let shape = CAShapeLayer()
    private let size: CGFloat
    private let color: NSColor

    init(size: CGFloat, color: NSColor) {
        self.size = size
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        shape.fillColor = nil
        shape.lineCap = .round
        layer?.addSublayer(shape)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let b = bounds
        shape.frame = b
        let c = CGPoint(x: b.midX, y: b.midY)
        let outer = min(b.width, b.height) * 0.46, inner = outer * 0.19
        let p = CGMutablePath()
        for i in 0..<10 {
            let a = Double(i) / 10 * .pi * 2
            let len = i % 2 == 0 ? outer : outer * 0.84
            p.move(to: CGPoint(x: c.x + CGFloat(cos(a)) * inner, y: c.y + CGFloat(sin(a)) * inner))
            p.addLine(to: CGPoint(x: c.x + CGFloat(cos(a)) * len, y: c.y + CGFloat(sin(a)) * len))
        }
        shape.path = p
        shape.lineWidth = max(1.6, size * 0.115)
        shape.strokeColor = resolved(color)
        if shape.animation(forKey: "spin") == nil {
            let r = CABasicAnimation(keyPath: "transform.rotation.z")
            r.fromValue = 0
            r.toValue = Double.pi * 2
            r.duration = 3.6
            r.repeatCount = .infinity
            shape.add(r, forKey: "spin")
        }
    }

    override func appearanceDidChange() { shape.strokeColor = resolved(color) }
}

/// The header title while it is being renamed: the trigger's box with an input. Enter or leaving
/// saves, Escape cancels.
@MainActor
final class HeaderRenameField: CView, NSTextFieldDelegate {
    private weak var state: AppState?
    private let field = NSTextField()
    private var gainedFocus = false

    init(state: AppState) {
        self.state = state
        super.init(frame: .zero)
        fill = DT.C.cdsFillFieldNS
        border = DT.C.cdsBorderStrongNS
        radius = DT.L.radiusMd
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = CFont.role(.prose, weight: 400)
        field.textColor = DT.C.cdsTextPrimaryNS
        field.placeholderString = "Session title"
        field.stringValue = state.renameDraftText
        field.delegate = self
        field.cell?.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.setAccessibilityLabel("Session title")
        addSubview(field)
    }
    required init?(coder: NSCoder) { fatalError() }

    func focus() {
        window?.makeFirstResponder(field)
        gainedFocus = true
    }

    override func layout() {
        super.layout()
        let h = field.fittingSize.height
        field.frame = NSRect(x: 8.z, y: centred(bounds.height, h), width: bounds.width - 16.z, height: h)
    }

    func controlTextDidChange(_ obj: Notification) { state?.renameDraftText = field.stringValue }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            gainedFocus = false
            state?.commitRename()
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            gainedFocus = false
            state?.renameTargetSessionId = nil
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard gainedFocus, let state, state.renameTargetSessionId != nil else { return }
        gainedFocus = false
        state.commitRename()
    }
}
