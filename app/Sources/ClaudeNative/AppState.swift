import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// Reference-type holder for a tab's transcript messages. Appending or updating a message mutates
/// in place (refcount 1: no 1500-element COW array copy) and does not write to `AppState.tabs`, so
/// the header bar, tab bar, composer, sidebar and window shell do zero work on tool calls and replies.
@MainActor
@Observable
final class TranscriptBox {
    @ObservationIgnored private var storage: [TranscriptMessage]
    /// Observed only for empty <-> non-empty transitions (FeedPane, ComposerHostView).
    private(set) var hasMessages: Bool
    /// Bumped on every mutation for observers that explicitly want transcript updates (EnvironmentPanel).
    var revision: Int = 0

    init(_ messages: [TranscriptMessage] = []) {
        self.storage = messages
        self.hasMessages = !messages.isEmpty
    }

    var messages: [TranscriptMessage] {
        get { storage }
        set {
            storage = newValue
            let has = !newValue.isEmpty
            if hasMessages != has { hasMessages = has }
            revision &+= 1
            StreamText.shared.bumpTranscript()
        }
    }

    /// Appends a new message or replaces a matching id near the tail without scanning all older messages.
    func appendOrUpdate(_ msg: TranscriptMessage) {
        if !msg.id.isEmpty {
            let start = max(0, storage.count - 40)
            if let existing = storage[start...].lastIndex(where: { $0.id == msg.id }) {
                storage[existing] = msg
                revision &+= 1
                StreamText.shared.bumpTranscript()
                return
            }
        }
        storage.append(msg)
        if !hasMessages { hasMessages = true }
        revision &+= 1
        StreamText.shared.bumpTranscript()
    }
}

struct OpenTab: Identifiable, Equatable {
    let id: String
    var sessionId: String?
    var forkFromSessionId: String? = nil
    var projectId: String
    var cwd: String
    var title: String
    let transcript: TranscriptBox
    @MainActor var messages: [TranscriptMessage] {
        get { transcript.messages }
        nonmutating set { transcript.messages = newValue }
    }
    var streamingBlocks: [StreamingBlockSnapshot] = []
    var status: SessionRuntimeStatus = .hibernated
    var pid: UInt32? = nil
    var model: String = "opus"
    var effort: String = "high"
    var permissionMode: String = "default"
    var fastMode: Bool = false
    var pendingPermissions: [PendingPermission] = []
    var subagentStatus: String? = nil
    /// Set while the CLI reports `status: compacting` (the live "Compacting session..." row).
    var compactingSince: Date? = nil
    var gitStatus: GitStatusInfo? = nil
    var envInfo: EnvironmentInfo? = nil
    var lastCostUsd: Double? = nil
    var lastDurationMs: UInt64? = nil
    var contextTokens: UInt64 = 0
    var hasUnreadCompletion: Bool = false
    var isLoadingTranscript: Bool = false
    /// The transcript on disk has messages older than the loaded ones (loaded page by page).
    var hasOlderMessages: Bool = false
    var isLoadingOlder: Bool = false
    var errorBanner: String? = nil
    var queuedMessages: [QueuedMessage] = []

    @MainActor init(
        id: String,
        sessionId: String?,
        forkFromSessionId: String? = nil,
        projectId: String,
        cwd: String,
        title: String,
        messages: [TranscriptMessage] = [],
        streamingBlocks: [StreamingBlockSnapshot] = [],
        status: SessionRuntimeStatus = .hibernated,
        pid: UInt32? = nil,
        model: String = "opus",
        effort: String = "high",
        permissionMode: String = "default",
        fastMode: Bool = false,
        pendingPermissions: [PendingPermission] = [],
        subagentStatus: String? = nil,
        compactingSince: Date? = nil,
        gitStatus: GitStatusInfo? = nil,
        envInfo: EnvironmentInfo? = nil,
        lastCostUsd: Double? = nil,
        lastDurationMs: UInt64? = nil,
        contextTokens: UInt64 = 0,
        hasUnreadCompletion: Bool = false,
        isLoadingTranscript: Bool = false,
        hasOlderMessages: Bool = false,
        isLoadingOlder: Bool = false,
        errorBanner: String? = nil,
        queuedMessages: [QueuedMessage] = []
    ) {
        self.id = id
        self.sessionId = sessionId
        self.forkFromSessionId = forkFromSessionId
        self.projectId = projectId
        self.cwd = cwd
        self.title = title
        self.transcript = TranscriptBox(messages)
        self.streamingBlocks = streamingBlocks
        self.status = status
        self.pid = pid
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
        self.fastMode = fastMode
        self.pendingPermissions = pendingPermissions
        self.subagentStatus = subagentStatus
        self.compactingSince = compactingSince
        self.gitStatus = gitStatus
        self.envInfo = envInfo
        self.lastCostUsd = lastCostUsd
        self.lastDurationMs = lastDurationMs
        self.contextTokens = contextTokens
        self.hasUnreadCompletion = hasUnreadCompletion
        self.isLoadingTranscript = isLoadingTranscript
        self.hasOlderMessages = hasOlderMessages
        self.isLoadingOlder = isLoadingOlder
        self.errorBanner = errorBanner
        self.queuedMessages = queuedMessages
    }

    static func == (lhs: OpenTab, rhs: OpenTab) -> Bool {
        lhs.id == rhs.id &&
        lhs.sessionId == rhs.sessionId &&
        lhs.forkFromSessionId == rhs.forkFromSessionId &&
        lhs.projectId == rhs.projectId &&
        lhs.cwd == rhs.cwd &&
        lhs.title == rhs.title &&
        lhs.transcript === rhs.transcript &&
        lhs.streamingBlocks == rhs.streamingBlocks &&
        lhs.status == rhs.status &&
        lhs.pid == rhs.pid &&
        lhs.model == rhs.model &&
        lhs.effort == rhs.effort &&
        lhs.permissionMode == rhs.permissionMode &&
        lhs.fastMode == rhs.fastMode &&
        lhs.pendingPermissions == rhs.pendingPermissions &&
        lhs.subagentStatus == rhs.subagentStatus &&
        lhs.compactingSince == rhs.compactingSince &&
        lhs.gitStatus == rhs.gitStatus &&
        lhs.envInfo == rhs.envInfo &&
        lhs.lastCostUsd == rhs.lastCostUsd &&
        lhs.lastDurationMs == rhs.lastDurationMs &&
        lhs.contextTokens == rhs.contextTokens &&
        lhs.hasUnreadCompletion == rhs.hasUnreadCompletion &&
        lhs.isLoadingTranscript == rhs.isLoadingTranscript &&
        lhs.hasOlderMessages == rhs.hasOlderMessages &&
        lhs.isLoadingOlder == rhs.isLoadingOlder &&
        lhs.errorBanner == rhs.errorBanner &&
        lhs.queuedMessages == rhs.queuedMessages
    }
}

@MainActor
@Observable
final class AppState {
    /// Background tasks of every session (not @Published here: the panel observes it directly).
    let bgTasks = BackgroundTaskStore()
    var isConnected = false
    var connectionError: String? = nil
    var daemonInfo: DaemonInfo? = nil
    var projects: [ProjectSummary] = []
    var sessions: [SessionSummary] = [] { didSet { sidebarRevision &+= 1; syncSessionCells(old: oldValue) } }
    /// Bumped when the session list or the sidebar model changes; keys the sidebar row cache.
    var sidebarRevision = 0
    /// Claude.app's sidebar (sections, pins, folds, nesting) merged with the clone's overlay.
    var sidebar = SidebarModel() { didSet { sidebarRevision &+= 1 } }
    /// Names of the user sections, for the "Move to section" menus.
    var sections: [String] { sidebar.sections.filter { $0.kind == "manual" }.map(\.name) }
    var activeWorkersList: [ActiveSessionState] = []
    /// Sessions another app (Claude.app, a terminal) holds right now, by session id.
    var holders: [String: HolderState] = [:]
    /// Remote Control of the sessions clauded runs, by session id.
    var remoteControl: [String: RemoteControlInfo] = [:]
    /// Proposed sessions the user started from their card: task id -> session id ("starting" while it starts).
    var proposalStarts: [String: String] = [:]
    /// Proposals that can no longer start, as clauded keeps them: task id -> "withdrawn" or "expired".
    var proposalClosed: [String: String] = [:]
    var selectedProjectFilter: String? = nil
    var searchQuery: String = ""
    var showArchived = false
    var tabs: [OpenTab] = [] { didSet { syncTabSummary() } }
    var activeTabId: String? = nil { didSet { syncTabSummary() } }
    /// Granular mirrors of `tabs` for observers that don't care about messages (sidebar, window shell).
    private(set) var activeSessionId: String? = nil
    private(set) var unreadTabSessionIds: Set<String> = []

    private func syncTabSummary() {
        let active = activeTabId.flatMap { id in tabs.first { $0.id == id }?.sessionId }
        if activeSessionId != active {
            activeSessionId = active
            VisibleSessions.shared.report()
        }
        var unread = Set<String>()
        for t in tabs where t.hasUnreadCompletion { if let s = t.sessionId { unread.insert(s) } }
        if unreadTabSessionIds != unread { unreadTabSessionIds = unread }
    }

    // Panels & Menus matching real Claude Code Desktop 1:1
    var showQuickSwitcher = false
    /// ⌘⇧K opens the switcher straight into the Messages scope.
    var switcherOpensMessages = false
    var showSettingsSheet = false
    var showShortcutsSheet = false
    var showMemoryModal = false
    /// Claude.app's "MCP servers" dialog for the active session (/mcp, Connectors header).
    var showMCPDialog = false
    var showSidebar = true
    var showEnvironmentPanel = false   // Middle-right icon (☰) - Screenshot 4
    var showWorkspaceDrawer = false    // Far-right icon (◧) - Screenshot 5
    var activeDrawerTool: RightDrawerTool = .launcher
    var drawerRequestedFile: String? = nil
    var drawerRequestedBrowserURL: String? = nil
    var transcriptViewMode: TranscriptViewMode = .normal
    /// The Terminal panel's shells per session (kept by clauded; HostSurroundings.swift).
    var terminals: [String: SessionTerminals] = [:]
    /// Sessions whose Terminal panel snapshot is being read (one load at a time).
    @ObservationIgnored var terminalLoads: Set<String> = []
    var lightbox: LightboxState? = nil

    // Composer data (ComposerStore.swift): server model catalog, plan usage, context per tab
    var modelCatalog: ModelCatalog? = nil
    var planUsage: PlanUsage? = nil
    var contextUsage: [String: ContextUsage] = [:]

    // 1:1 Claude.app UI Zoom (Ctrl/Cmd + / - / 0) with transient HUD badge
    var uiZoom: CGFloat = 1.0 {
        didSet {
            UIZoom.factor = uiZoom
            // A test copy shares the owner's defaults domain: never persist its zoom.
            Prefs.store.set(Double(uiZoom), forKey: Self.zoomDefaultsKey)
            WindowChrome.shared.relayout()
        }
    }
    var showZoomHud = false
    private var zoomHudHideTask: Task<Void, Never>? = nil
    nonisolated(unsafe) private var zoomKeyMonitor: Any? = nil

    // 1:1 Claude.app Hover-Peek Sidebar when collapsed
    var isPeekingSidebar = false
    var isHoveringSidebarTrigger = false
    var isHoveringPeekSidebar = false
    private var peekCloseTask: Task<Void, Never>? = nil

    // Multi-tab Workspace Drawer state (Changes, Files, Terminal, Browser)
    var openDrawerTabs: [RightDrawerTool] = []
    var keepComputerAwake = false {
        didSet { updateCaffeinate() }
    }

    // Rename & New Section sheets
    var renameTargetSessionId: String? = nil
    var renameTargetProjectId: String? = nil
    var renameDraftText: String = ""
    var showNewSectionSheet = false
    var newSectionDraft: String = ""

    // Navigation history (< >)
    var navHistory: [String] = []
    var navCursor: Int = -1
    var autocompleteFiles: [String] = []

    var appearanceMode: AppAppearanceMode = .system {
        didSet {
            Prefs.store.set(appearanceMode.rawValue, forKey: "appearanceMode")
            applyAppearance()
        }
    }

    let client: DaemonClient
    private var pendingDelta: (sid: String, parent: String?, kind: String, block: Int, text: String)?
    private var deltaFlushScheduled = false
    private var defaultCwd: String
    private var caffeinateProc: Process?

    init() {
        BootClock.mark("appstate-init")
        self.client = DaemonClient()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let projectsPath = "\(home)/Projects"
        self.defaultCwd = FileManager.default.fileExists(atPath: projectsPath) ? projectsPath : home

        client.onConnectionChanged = { [weak self] connected in
            Task { @MainActor in
                self?.isConnected = connected
                if connected {
                    self?.connectionError = nil
                    await self?.refreshInitialState()
                }
            }
        }

        client.onEvent = { [weak self] event in
            Task { @MainActor in
                self?.receive(event)
            }
        }

        if let saved = Prefs.store.string(forKey: "appearanceMode"),
           let parsed = AppAppearanceMode(rawValue: saved) {
            self._appearanceMode = parsed  // the backing store: no didSet inside init
        }
        // Sizes are Claude.app CSS px, so the zoom factor means the same thing as in
        // Claude.app. First run inherits the user's Claude.app zoom.
        let savedZoom = Prefs.store.double(forKey: Self.zoomDefaultsKey)
        if savedZoom >= 0.5 && savedZoom <= 2.0 {
            self._uiZoom = CGFloat(savedZoom)
        } else if let claudeZoom = Self.claudeAppZoomFactor() {
            self._uiZoom = claudeZoom
        }
        UIZoom.factor = uiZoom  // observers do not run inside init
        applyAppearance()
        installZoomKeyMonitor()
        requestNotificationPermission()
        BootClock.mark("appstate-ready")
        // Connect and ask for the first screen's data now, off the main thread, while SwiftUI
        // still builds the window (StartupPrefetch.swift).
        Task.detached(priority: .userInitiated) { [self] in
            await bootConnect()
        }
    }

    private static let zoomDefaultsKey = "uiZoomFactor.v2"

    /// Chromium zoom levels (each step is 1.2^0.5), which Electron's zoomIn/zoomOut
    /// roles use in Claude.app: ..., 0.83, 0.91, 1.0, 1.095, 1.2, 1.31, 1.44, ...
    private static let zoomSteps: [CGFloat] = (-4...6).map { CGFloat(pow(1.2, Double($0) * 0.5)) }

    /// Claude.app persists its window zoom in config.json (`windowControlsZoomFactor`).
    static func claudeAppZoomFactor() -> CGFloat? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/config.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let z = obj["windowControlsZoomFactor"] as? Double, z >= 0.5, z <= 2.0 else { return nil }
        return CGFloat(z)
    }

    func zoomIn() {
        let next = Self.zoomSteps.first(where: { $0 > uiZoom + 0.005 }) ?? Self.zoomSteps.last!
        applyZoom(next)
    }

    func zoomOut() {
        let prev = Self.zoomSteps.last(where: { $0 < uiZoom - 0.005 }) ?? Self.zoomSteps.first!
        applyZoom(prev)
    }

    func resetZoom() {
        applyZoom(1.0)
    }

    /// Exact zoom step comparison tolerant to the irrational Chromium factors.
    var zoomPercentLabel: String { "\(Int((uiZoom * 100).rounded()))%" }

    private func applyZoom(_ value: CGFloat) {
        uiZoom = value  // relayout at the new size; animating it would only blend two layouts
        withAnimation(ClaudeMotion.reveal) {
            showZoomHud = true
        }
        zoomHudHideTask?.cancel()
        zoomHudHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(ClaudeMotion.reveal) {
                self.showZoomHud = false
            }
        }
    }

    /// Works in both EN and RU keyboard layouts, with EITHER Ctrl (+/- / 0) OR Cmd (+/- / 0)!
    private func installZoomKeyMonitor() {
        zoomKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            let isCtrlOrCmd = (mods == .control || mods == .command)
            guard isCtrlOrCmd else { return event }
            switch event.keyCode {
            case 24, 69: // =/+ or Numpad +
                Task { @MainActor in self?.zoomIn() }
                return nil
            case 27, 78: // - or Numpad -
                Task { @MainActor in self?.zoomOut() }
                return nil
            case 29, 82: // 0 or Numpad 0
                Task { @MainActor in self?.resetZoom() }
                return nil
            default:
                return event
            }
        }
    }

    func setHoveringSidebarTrigger(_ hovering: Bool) {
        isHoveringSidebarTrigger = hovering
        updateSidebarPeek()
    }

    func setHoveringPeekSidebar(_ hovering: Bool) {
        isHoveringPeekSidebar = hovering
        updateSidebarPeek()
    }

    private func updateSidebarPeek() {
        guard !showSidebar else {
            isPeekingSidebar = false
            peekCloseTask?.cancel()
            return
        }
        if isHoveringSidebarTrigger || isHoveringPeekSidebar {
            peekCloseTask?.cancel()
            if !isPeekingSidebar {
                withAnimation(ClaudeMotion.panel) {
                    isPeekingSidebar = true
                }
            }
        } else {
            peekCloseTask?.cancel()
            peekCloseTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 230_000_000)
                guard !Task.isCancelled else { return }
                if !self.isHoveringSidebarTrigger && !self.isHoveringPeekSidebar {
                    withAnimation(ClaudeMotion.panel) {
                        self.isPeekingSidebar = false
                    }
                }
            }
        }
    }

    var activeTab: OpenTab? {
        guard let id = activeTabId else { return nil }
        return tabs.first(where: { $0.id == id })
    }

    var activeTabIndex: Int? {
        guard let id = activeTabId else { return nil }
        return tabs.firstIndex(where: { $0.id == id })
    }

    var activeSessionSummary: SessionSummary? {
        guard let sid = activeTab?.sessionId else { return nil }
        return sessionSummary(sid)
    }

    /// One observable cell per session summary: a view that shows one session (the title bar, a
    /// breadcrumb) reads its cell, so another session's status change does not re-render it. Only
    /// readers of the whole list (the sidebar) depend on `sessions` itself. Cells are created on
    /// first read, so a view that asks before the list arrives still hears about it.
    @Observable final class SessionCell { var summary: SessionSummary? }
    @ObservationIgnored private var sessionCells: [String: SessionCell] = [:]

    func sessionSummary(_ sessionId: String) -> SessionSummary? {
        if let c = sessionCells[sessionId] { return c.summary }
        let c = SessionCell()
        sessionCells[sessionId] = c
        c.summary = sessions.first(where: { $0.sessionId == sessionId })
        return c.summary
    }

    private func syncSessionCells(old: [SessionSummary]) {
        var seen = Set<String>()
        for s in sessions {
            seen.insert(s.sessionId)
            if let c = sessionCells[s.sessionId], c.summary != s { c.summary = s }
        }
        for s in old where !seen.contains(s.sessionId) { sessionCells[s.sessionId]?.summary = nil }
    }

    /// A status event arrives for every change of a worker; most repeat what the app already shows,
    /// and Observation notifies on every write, so only a different value is stored.
    func setDaemonInfo(_ info: DaemonInfo) {
        if daemonInfo != info { daemonInfo = info }
    }

    var filteredSessions: [SessionSummary] {
        sessions.filter { s in
            if let proj = selectedProjectFilter, s.projectId != proj {
                return false
            }
            if !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                let q = searchQuery.lowercased()
                return s.title.lowercased().contains(q)
                    || s.projectName.lowercased().contains(q)
                    || (s.gitBranch?.lowercased().contains(q) ?? false)
            }
            return true
        }
    }

    /// The name the account goes by (`oauthAccount.displayName` in ~/.claude.json), as Claude.app
    /// shows it; read once, the file is never written here.
    private static let claudeAccountName: String? = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let acc = obj["oauthAccount"] as? [String: Any] else { return nil }
        let name = ((acc["displayName"] as? String) ?? (acc["fullName"] as? String))?.trimmingCharacters(in: .whitespaces)
        return name?.isEmpty == false ? name : nil
    }()

    var accountDisplayName: String {
        if let name = Self.claudeAccountName { return name }
        if let email = daemonInfo?.accountEmail, !email.isEmpty {
            let local = email.split(separator: "@").first.map(String.init) ?? email
            return local.capitalized
        }
        return NSFullUserName().split(separator: " ").first.map(String.init) ?? "User"
    }

    var accountPlanShort: String {
        guard let sub = daemonInfo?.subscriptionType else { return "Code" }
        return sub.replacingOccurrences(of: "Claude ", with: "")
    }

    func applyAppearance() {
        // @State creates the app state with the App struct, before NSApplication exists; the
        // appearance is applied again when the window appears.
        guard let app = NSApp else { return }
        _ = app
        switch appearanceMode {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func cycleAppearance() {
        let all = AppAppearanceMode.allCases
        let next = all[((all.firstIndex(of: appearanceMode) ?? 0) + 1) % all.count]
        appearanceMode = next
    }

    private func updateCaffeinate() {
        if keepComputerAwake {
            if caffeinateProc == nil {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
                p.arguments = ["-i"]
                try? p.run()
                caffeinateProc = p
            }
        } else {
            caffeinateProc?.terminate()
            caffeinateProc = nil
        }
    }

    func toggleEnvironmentPanel() {
        withAnimation(ClaudeMotion.panel) {
            showEnvironmentPanel.toggle()
            if showEnvironmentPanel {
                showWorkspaceDrawer = false
                if let tab = activeTab {
                    Task { await refreshEnvironment(tabId: tab.id, cwd: tab.cwd, projectId: tab.projectId) }
                }
            }
        }
    }

    func toggleWorkspaceDrawer(tool: RightDrawerTool? = nil) {
        withAnimation(ClaudeMotion.panel) {
            if let t = tool {
                if t != .launcher && !openDrawerTabs.contains(t) {
                    openDrawerTabs.append(t)
                }
                if showWorkspaceDrawer && activeDrawerTool == t {
                    showWorkspaceDrawer = false
                } else {
                    activeDrawerTool = t
                    showWorkspaceDrawer = true
                    showEnvironmentPanel = false
                }
            } else {
                showWorkspaceDrawer.toggle()
                if showWorkspaceDrawer {
                    showEnvironmentPanel = false
                }
            }
        }
    }

    func closeDrawerTab(_ tool: RightDrawerTool) {
        openDrawerTabs.removeAll { $0 == tool }
        if activeDrawerTool == tool {
            activeDrawerTool = openDrawerTabs.last ?? .launcher
        }
    }

    func connect() async {
        do {
            try await client.connectOrLaunchDaemon()
            isConnected = true
            connectionError = nil
            BootClock.mark("connected")
            // No refresh here: connectOrLaunchDaemon already reported the connection through
            // onConnectionChanged, which runs refreshInitialState (it used to run twice at start).
        } catch {
            isConnected = false
            connectionError = error.localizedDescription
        }
    }

    func refreshInitialState() async {
        loadModelCatalog()
        // A daemon that just (re)started knows neither: tell it again on every connection.
        HostWatch.shared.reportThinkingDisplay(self)
        VisibleSessions.shared.report(force: true)
        refreshPlanUsage(startup: true)
        Task { await refreshScheduledResumes() }
        typealias SessionsResp = StartupSessions
        typealias ActiveResp = StartupActive

        // The three answers are independent: ask together, apply in order. The first refresh of a
        // run takes the answers that start-up already asked for.
        let pre = StartupBox.shared.take()
        let client = self.client
        let archived = showArchived
        async let infoReq: DaemonInfo? = { if let p = pre { return await p.info.value }; return try? await client.request(["op": "get_info"], as: DaemonInfo.self) }()
        async let activeReq: ActiveResp? = { if let p = pre { return await p.active.value }; return try? await client.request(["op": "list_active_sessions"], as: ActiveResp.self) }()
        if let info = await infoReq {
            setDaemonInfo(info)
        }
        let sessionsAnswer: SessionsResp?
        if let p = pre, !archived { sessionsAnswer = await p.sessions.value }
        else {
            sessionsAnswer = try? await client.request([
                "op": "list_sessions",
                "limit": 300,
                "include_archived": archived
            ], as: SessionsResp.self)
        }
        if let resp = sessionsAnswer {
            projects = resp.projects
            sessions = resp.sessions
            if let sb = resp.sidebar { applySidebar(sb) }
            BootClock.mark("sessions-listed")
            TestHooks.openRequestedSession(in: self)
        }

        Task { await refreshHolders() }
        if let activeResp = await activeReq {
            activeWorkersList = activeResp.sessions
            for active in activeResp.sessions {
                if let rc = active.remoteControl { remoteControl[active.sessionId] = rc }
                if let idx = tabs.firstIndex(where: { $0.sessionId == active.sessionId || $0.id == active.sessionId }) {
                    tabs[idx].status = active.status
                    tabs[idx].pid = active.pid
                    tabs[idx].pendingPermissions = active.pendingPermissions
                    tabs[idx].streamingBlocks = active.streamingBlocks
                } else {
                    let matchingSummary = sessions.first(where: { $0.sessionId == active.sessionId })
                    var tab = OpenTab(
                        id: active.sessionId,
                        sessionId: active.sessionId,
                        projectId: active.projectId,
                        cwd: active.cwd,
                        title: matchingSummary?.title ?? "Active Session",
                        streamingBlocks: active.streamingBlocks,
                        status: active.status,
                        pid: active.pid,
                        model: active.model ?? matchingSummary?.model ?? "opus",
                        effort: matchingSummary?.effort ?? "high",
                        permissionMode: active.permissionMode ?? matchingSummary?.permissionMode ?? "default",
                        pendingPermissions: active.pendingPermissions,
                        contextTokens: matchingSummary?.contextTokens ?? 0
                    )
                    tab.fastMode = matchingSummary?.fastMode ?? false
                    tab.isLoadingTranscript = true
                    tabs.append(tab)
                    if activeTabId == nil {
                        activeTabId = tab.id
                        recordNavHistory(tab.id)
                    }
                    await loadTranscriptForTab(tabId: tab.id, projectId: active.projectId, sessionId: active.sessionId)
                    await refreshGitStatus(tabId: tab.id, cwd: active.cwd)
                }
            }
        }

        if tabs.isEmpty {
            if let first = sessions.first {
                openSession(first)
            } else {
                openNewTab(cwd: defaultCwd)
            }
        }
    }

    func applySidebar(_ sb: SidebarModel) {
        if sidebar != sb { sidebar = sb }
        // Claude.app's stored width seeds the clone once, until the user drags it here.
        if let w = sb.sidebarWidth { SidebarWidth.shared.seed(fromClaudeApp: CGFloat(w)) }
    }

    /// One sidebar edit (pin, unread, assign to section, fold...). The daemon applies it to the
    /// clone's overlay (Claude.app's own files are never written) and returns the merged model.
    func sidebarEdit(_ action: String, key: String? = nil, name: String? = nil, flag: Bool? = nil) {
        var req: [String: Any] = ["op": "sidebar_edit", "action": action]
        if let key { req["key"] = key }
        if let name { req["name"] = name }
        if let flag { req["flag"] = flag }
        struct Resp: Decodable { let sidebar: SidebarModel }
        // Folds and pins answer at once; the daemon's merged model replaces this a moment later.
        switch action {
        case "family_collapsed":
            sidebar.collapsedFamilies.removeAll { $0 == key }
            if flag != false, let key { sidebar.collapsedFamilies.append(key) }
        case "section_collapsed":
            if let i = sidebar.sections.firstIndex(where: { $0.id == key }) { sidebar.sections[i].collapsed = flag ?? true }
        case "pin":
            sidebar.pinned.removeAll { $0 == key }
            if flag != false, let key { sidebar.pinned.append(key) }
        default: break
        }
        Task {
            if let r = try? await client.request(req, as: Resp.self) {
                applySidebar(r.sidebar)
                await refreshSessionsList()
            }
        }
    }

    func refreshSessionsList() async {
        struct SessionsResp: Decodable {
            let projects: [ProjectSummary]
            let sessions: [SessionSummary]
            let sidebar: SidebarModel?
        }
        struct ActiveResp: Decodable {
            let sessions: [ActiveSessionState]
        }
        if let resp = try? await client.request([
            "op": "list_sessions",
            "limit": 300,
            "include_archived": showArchived
        ], as: SessionsResp.self) {
            projects = resp.projects
            sessions = resp.sessions
            if let sb = resp.sidebar { applySidebar(sb) }
        }
        if let info = try? await client.request(["op": "get_info"], as: DaemonInfo.self) {
            setDaemonInfo(info)
        }
        if let activeResp = try? await client.request(["op": "list_active_sessions"], as: ActiveResp.self) {
            activeWorkersList = activeResp.sessions
        }
    }

    /// Session lineage for the breadcrumb bar: the parents this session was forked from, then
    /// the session itself. Empty for a session without a parent, so the bar only appears for forks.
    var activeBreadcrumbs: [SessionBreadcrumb] {
        var result: [SessionBreadcrumb] = []
        var seen = Set<String>()

        // 1. Walk parent->child fork lineage first if active session is a child/fork
        if let activeSid = activeTab?.sessionId,
           let current = sessionSummary(activeSid) {
            var lineage: [SessionSummary] = []
            var cursor = current
            var guardCount = 0
            while let pid = cursor.parentSessionId, guardCount < 4,
                  let parent = sessionSummary(pid) {
                lineage.insert(parent, at: 0)
                cursor = parent
                guardCount += 1
            }
            for p in lineage {
                if seen.insert(p.sessionId).inserted {
                    result.append(SessionBreadcrumb(
                        id: "par-\(p.sessionId)",
                        sessionId: p.sessionId,
                        title: p.title,
                        projectName: p.projectName,
                        isParent: true
                    ))
                }
            }
        }

        // 2. The active session closes the trail, so the bar reads "Parent > this session".
        //    Recently visited sessions are not crumbs: the tab strip and Back/Forward
        //    already show them, and repeating them here made the two rows identical.
        if !result.isEmpty, let activeSid = activeTab?.sessionId,
           let current = sessionSummary(activeSid) {
            result.append(SessionBreadcrumb(
                id: "cur-\(current.sessionId)",
                sessionId: current.sessionId,
                title: current.title,
                projectName: current.projectName,
                isParent: false
            ))
        }
        return result
    }

    /// Resolve cross-session links from chat prose: `#local_<uuid>`, `local_<uuid>`, `#<cli_uuid>`, `claude://...`, or exact title.
    @discardableResult
    func openLinkedSession(href: String) -> Bool {
        let cleaned = href
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "claude://claude.ai/chat/", with: "")
            .replacingOccurrences(of: "claude://session/", with: "")
            .replacingOccurrences(of: "session://", with: "")
        let bare = cleaned.hasPrefix("#") ? String(cleaned.dropFirst()) : cleaned
        guard !bare.isEmpty else { return false }
        if bare.hasPrefix("terminal/") { return openTerminalLink(bare) }

        if let match = sessions.first(where: {
            $0.localSessionId == bare
                || $0.sessionId == bare
                || ($0.localSessionId != nil && bare.contains($0.localSessionId!))
                || bare.contains($0.sessionId)
                || $0.title.caseInsensitiveCompare(bare) == .orderedSame
        }) {
            openSession(match)
            return true
        }
        return false
    }

    /// "Ask in side chat" on a selection: Claude.app starts the `/btw` side question with the
    /// selected text as its subject. The clone has the same slash command, so the composer gets
    /// `/btw` followed by the quoted selection, ready for the question.
    func askInSideChat(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        openSideChat(question: "About this:\n" + String(trimmed.prefix(1500)).components(separatedBy: "\n").map { "> \($0)" }.joined(separator: "\n") + "\n\n")
    }

    /// Cmd+D and "Dictate a reply": dictation into the active session's composer.
    func toggleDictation() {
        guard let idx = activeTabIndex else { return }
        let id = tabs[idx].id
        Dictation.shared.toggle(Dictation.Target(
            id: "composer:\(id)", cwd: tabs[idx].cwd,
            get: { DraftStore.shared[id].text },
            set: { DraftStore.shared[id].text = $0 }
        ))
    }

    func quoteInComposer(_ text: String, sourceLabel: String? = nil) {
        guard let idx = activeTabIndex else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let excerpt = String(trimmed.prefix(360))
        let quoted = excerpt
            .components(separatedBy: "\n")
            .map { "> \($0)" }
            .joined(separator: "\n")
        let header = sourceLabel.map { "> [\($0)]\n" } ?? ""
        let existing = DraftStore.shared[tabs[idx].id].text
        let sep = existing.isEmpty ? "" : "\n\n"
        DraftStore.shared[tabs[idx].id].text = "\(existing)\(sep)\(header)\(quoted)\n\n"
    }

    func addDiffComment(file: String, line: Int, code: String, comment: String) {
        guard let idx = activeTabIndex else { return }
        let c = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        let cleanCode = code.trimmingCharacters(in: .whitespaces)
        let block = "Comment on `\(file):\(line)`:\n> `\(cleanCode)`\n\(c)"
        let existing = DraftStore.shared[tabs[idx].id].text
        let sep = existing.isEmpty ? "" : "\n\n"
        DraftStore.shared[tabs[idx].id].text = "\(existing)\(sep)\(block)\n\n"
    }

    /// `around`: open at this record (history search). It is loaded even when deep in history, and
    /// the feed scrolls to it and flashes it (`SearchReveal`).
    func openSession(_ session: SessionSummary, around: String? = nil, query: String? = nil, terms: [String] = [], snippet: String? = nil) {
        if let around {
            SearchReveal.shared.ask(sessionId: session.sessionId, uuid: around, query: query, terms: terms, snippet: snippet)
        }
        // Clear unread flag when user opens session
        if session.isUnread {
            updateMeta(sessionId: session.sessionId, projectId: session.projectId, unread: false)
        }

        if let existing = tabs.firstIndex(where: { $0.sessionId == session.sessionId || $0.id == session.sessionId }) {
            let tid = tabs[existing].id
            recordNavHistory(tid)
            activeTabId = tid
            tabs[existing].hasUnreadCompletion = false
            if showEnvironmentPanel {
                Task { await refreshEnvironment(tabId: tid, cwd: session.cwd, projectId: session.projectId) }
            }
            // Not directly matched by message id (either older than the loaded page, or a later record
            // uuid of a multi-part assistant reply): ask the daemon for `around_uuid` + `target_id`.
            if let around, !tabs[existing].messages.contains(where: { $0.id == around }) {
                Task {
                    let resp = try? await startTranscriptFetch(projectId: session.projectId, sessionId: session.sessionId, around: around).value
                    guard let resp, let i = tabs.firstIndex(where: { $0.id == tid }) else { return }
                    tabs[i].messages = resp.messages
                    tabs[i].hasOlderMessages = resp.has_more ?? false
                    SearchReveal.shared.ask(
                        sessionId: session.sessionId,
                        uuid: resp.target_id ?? around,
                        query: query,
                        terms: terms,
                        snippet: snippet
                    )
                }
            }
            return
        }

        var tab = OpenTab(
            id: session.sessionId,
            sessionId: session.sessionId,
            projectId: session.projectId,
            cwd: session.cwd,
            title: session.title,
            status: session.status,
            model: session.model ?? daemonInfo?.models.first?.value ?? "opus",
            effort: session.effort ?? "high",
            permissionMode: session.permissionMode ?? "default",
            contextTokens: session.contextTokens ?? 0,
            isLoadingTranscript: true
        )
        tab.fastMode = session.fastMode ?? false
        let fetch = startTranscriptFetch(projectId: session.projectId, sessionId: session.sessionId, around: around)
        tabs.append(tab)
        recordNavHistory(tab.id)
        activeTabId = tab.id

        Task {
            await loadTranscriptForTab(
                tabId: tab.id,
                projectId: session.projectId,
                sessionId: session.sessionId,
                fetch: fetch,
                revealAround: around.map { (uuid: $0, query: query, terms: terms, snippet: snippet) }
            )
            await refreshGitStatus(tabId: tab.id, cwd: session.cwd)
            if showEnvironmentPanel {
                await refreshEnvironment(tabId: tab.id, cwd: session.cwd, projectId: session.projectId)
            }
        }
    }

    func openNewTab(cwd: String? = nil) {
        let targetCwd = cwd
            ?? activeTab?.cwd
            ?? projects.first(where: { $0.projectId == selectedProjectFilter })?.cwd
            ?? defaultCwd
        let tabId = "tab-\(UUID().uuidString.prefix(8))"
        let projId = targetCwd.replacingOccurrences(of: "/", with: "-")
        let folderName = URL(fileURLWithPath: targetCwd).lastPathComponent
        let defaultModel = daemonInfo?.models.first(where: { $0.value != "default" && !$0.displayName.lowercased().hasPrefix("default") })?.value ?? "opus"

        let tab = OpenTab(
            id: tabId,
            sessionId: nil,
            projectId: projId,
            cwd: targetCwd,
            title: "New session · \(folderName)",
            status: .hibernated,
            model: defaultModel
        )
        tabs.append(tab)
        recordNavHistory(tab.id)
        activeTabId = tab.id
        applyCLIDefaults(tabId: tab.id, cwd: targetCwd)

        Task {
            await refreshGitStatus(tabId: tab.id, cwd: targetCwd)
        }
    }

    /// A new session starts the way the CLI itself would start in that folder, which is what
    /// Claude.app reads too: the model and effort the CLI applies (settings.json `model` and
    /// `effortLevel`, else its own defaults) and the permission mode the settings give
    /// (`permissions.defaultMode`). What the user picks before the answer arrives is kept.
    func applyCLIDefaults(tabId: String, cwd: String) {
        guard let t = tabs.first(where: { $0.id == tabId }) else { return }
        let (model0, effort0, mode0) = (t.model, t.effort, t.permissionMode)
        Task {
            guard let v = await cliTry(.getSettings, session: nil, cwd: cwd, timeout: 30),
                  let i = tabs.firstIndex(where: { $0.id == tabId }), tabs[i].sessionId == nil, tabs[i].messages.isEmpty else { return }
            if tabs[i].model == model0, let m = v["applied"]?["model"]?.stringValue,
               let row = ComposerPicker.selected(in: pickerModels, raw: m) {
                tabs[i].model = row.value
            }
            if tabs[i].effort == effort0, let e = v["applied"]?["effort"]?.stringValue, !e.isEmpty,
               selectedPickerModel(for: tabs[i]).map({ $0.effortLevels.contains(e) }) ?? true {
                tabs[i].effort = e
            }
            if tabs[i].permissionMode == mode0, let mode = Self.settingsDefaultMode(v) {
                tabs[i].permissionMode = mode
            }
        }
    }

    /// `permissions.defaultMode` from the CLI's settings, as Claude.app takes it (`j_`): a mode
    /// that does more without asking counts only from settings the user owns, so a checked-in
    /// project file cannot start sessions in bypass or auto (nor a project file in Accept edits).
    static func settingsDefaultMode(_ v: JSONValue) -> String? {
        guard let mode = v["effective"]?["permissions"]?["defaultMode"]?.stringValue, !mode.isEmpty else { return nil }
        let doesMore: Set<String> = ["bypassPermissions", "auto", "acceptEdits"]
        guard doesMore.contains(mode) else { return mode }
        let notFrom: Set<String> = mode == "acceptEdits" ? ["project"] : ["project", "local"]
        for s in (v["sources"]?.asArray ?? []).reversed() where s["settings"]?["permissions"]?["defaultMode"]?.stringValue != nil {
            let source = (s["source"]?.stringValue ?? "").replacingOccurrences(of: "Settings", with: "")
            return notFrom.contains(source) ? nil : mode
        }
        return mode
    }

    func forkActiveSession() {
        guard let cur = activeTab, let sid = cur.sessionId else { return }
        let tabId = "tab-\(UUID().uuidString.prefix(8))"
        let forked = OpenTab(
            id: tabId,
            sessionId: nil,
            forkFromSessionId: sid,
            projectId: cur.projectId,
            cwd: cur.cwd,
            title: "\(cur.title) (fork)",
            messages: cur.messages,
            status: .hibernated,
            model: cur.model,
            effort: cur.effort,
            permissionMode: cur.permissionMode,
            gitStatus: cur.gitStatus,
            contextTokens: cur.contextTokens
        )
        tabs.append(forked)
        recordNavHistory(forked.id)
        activeTabId = forked.id
    }

    func copyTranscriptMarkdown() {
        guard let tab = activeTab else { return }
        var out: [String] = ["# \(tab.title)\n"]
        for m in tab.messages {
            let role = m.role == "user" ? "## User" : "## Claude"
            let texts = m.blocks.compactMap { b -> String? in
                if case .text(let t) = b { return t }
                return nil
            }
            if !texts.isEmpty {
                out.append("\(role)\n\n\(texts.joined(separator: "\n\n"))")
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(out.joined(separator: "\n\n---\n\n"), forType: .string)
    }

    func startRename(sessionId: String, projectId: String, currentTitle: String) {
        renameTargetSessionId = sessionId
        renameTargetProjectId = projectId
        renameDraftText = currentTitle
    }

    func commitRename() {
        guard let sid = renameTargetSessionId else { return }
        let trimmed = renameDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            renameTargetSessionId = nil
            return
        }
        updateMeta(sessionId: sid, projectId: renameTargetProjectId, title: trimmed)
        syncTitleToCLI(sessionId: sid, title: trimmed)
        renameTargetSessionId = nil
    }

    func updateMeta(
        sessionId: String,
        projectId: String? = nil,
        title: String? = nil,
        pinned: Bool? = nil,
        unread: Bool? = nil,
        archived: Bool? = nil,
        section: String? = nil
    ) {
        if let idx = sessions.firstIndex(where: { $0.sessionId == sessionId }) {
            if let t = title { sessions[idx].title = t }
            if let p = pinned { sessions[idx].isPinned = p }
            if let u = unread { sessions[idx].isUnread = u }
            if let a = archived {
                sessions[idx].isArchived = a
                if a && !showArchived {
                    sessions.remove(at: idx)
                }
            }
            if let s = section { sessions[idx].section = s.isEmpty ? nil : s }
        }
        if let t = title, let tIdx = tabs.firstIndex(where: { $0.sessionId == sessionId }) {
            tabs[tIdx].title = t
        }
        if archived == true, let tIdx = tabs.firstIndex(where: { $0.sessionId == sessionId }) {
            closeTab(id: tabs[tIdx].id)
        }

        let key = sessions.first(where: { $0.sessionId == sessionId })?.key
        if let key {
            if let p = pinned { sidebarEdit("pin", key: key, flag: p) }
            if let u = unread { sidebarEdit("unread", key: key, flag: u) }
            if let sec = section { sidebarEdit("assign", key: key, name: sec) }
        }
        guard title != nil || archived != nil else { return }
        var req: [String: Any] = [
            "op": "update_session_meta",
            "session_id": sessionId
        ]
        if let pid = projectId { req["project_id"] = pid }
        if let t = title { req["title"] = t }
        if let a = archived { req["archived"] = a }

        Task {
            _ = try? await client.request(req, as: JSONValue.self)
            await refreshSessionsList()
        }
    }

    func createSection(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sidebarEdit("create_section", name: trimmed)
    }

    func deleteSession(_ session: SessionSummary) {
        sessions.removeAll { $0.sessionId == session.sessionId }
        if let tabIdx = tabs.firstIndex(where: { $0.sessionId == session.sessionId }) {
            closeTab(id: tabs[tabIdx].id)
        }
        Task {
            _ = try? await client.request([
                "op": "delete_session",
                "project_id": session.projectId,
                "session_id": session.sessionId
            ], as: JSONValue.self)
        }
    }

    func deleteActiveSession() {
        guard let tab = activeTab, let sid = tab.sessionId else { return }
        if let sum = sessions.first(where: { $0.sessionId == sid }) {
            deleteSession(sum)
        } else {
            closeTab(id: tab.id)
        }
    }

    var canGoBack: Bool { navCursor > 0 }
    var canGoForward: Bool { navCursor >= 0 && navCursor < navHistory.count - 1 }

    private func recordNavHistory(_ tabId: String) {
        if navCursor >= 0 && navCursor < navHistory.count && navHistory[navCursor] == tabId {
            return
        }
        if navCursor < navHistory.count - 1 {
            navHistory.removeSubrange((navCursor + 1)..<navHistory.count)
        }
        navHistory.append(tabId)
        navCursor = navHistory.count - 1
    }

    func navigateBack() {
        guard canGoBack else { return }
        navCursor -= 1
        let target = navHistory[navCursor]
        if tabs.contains(where: { $0.id == target }) {
            activeTabId = target
        }
    }

    func navigateForward() {
        guard canGoForward else { return }
        navCursor += 1
        let target = navHistory[navCursor]
        if tabs.contains(where: { $0.id == target }) {
            activeTabId = target
        }
    }

    func pickFolderForNewTab() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Project"
        if panel.runModal() == .OK, let url = panel.url {
            openNewTab(cwd: url.path)
        }
    }

    func addFolderToActiveComposer() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Folder"
        if panel.runModal() == .OK, let url = panel.url, let idx = activeTabIndex {
            if !DraftStore.shared[tabs[idx].id].text.isEmpty && !DraftStore.shared[tabs[idx].id].text.hasSuffix(" ") {
                DraftStore.shared[tabs[idx].id].text.append(" ")
            }
            DraftStore.shared[tabs[idx].id].text.append("@\(url.path) ")
        }
    }

    func selectTab(at index: Int) {
        guard index >= 0 && index < tabs.count else { return }
        let tid = tabs[index].id
        recordNavHistory(tid)
        activeTabId = tid
        tabs[index].hasUnreadCompletion = false
    }

    func selectTab(id: String) {
        if let idx = tabs.firstIndex(where: { $0.id == id }) {
            recordNavHistory(id)
            activeTabId = id
            tabs[idx].hasUnreadCompletion = false
        }
    }

    func closeTab(id: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: idx)
        navHistory.removeAll { $0 == id }
        if navCursor >= navHistory.count {
            navCursor = navHistory.count - 1
        }
        if removed.status == .idle, let sid = removed.sessionId {
            Task {
                _ = try? await client.request(["op": "hibernate_session", "session_id": sid], as: JSONValue.self)
            }
        }
        if activeTabId == id {
            if !tabs.isEmpty {
                let nextIdx = min(idx, tabs.count - 1)
                activeTabId = tabs[nextIdx].id
            } else {
                openNewTab()
            }
        }
    }

    func hibernateAllIdleWorkers() {
        let idleSids = tabs.compactMap { $0.status == .idle ? $0.sessionId : nil }
            + activeWorkersList.compactMap { $0.status == .idle ? $0.sessionId : nil }
        let unique = Array(Set(idleSids))
        Task {
            for sid in unique {
                _ = try? await client.request(["op": "hibernate_session", "session_id": sid], as: JSONValue.self)
            }
            await refreshSessionsList()
        }
    }

    func openFileInDrawer(_ relativePath: String) {
        drawerRequestedFile = relativePath
        withAnimation(ClaudeMotion.panel) {
            activeDrawerTool = .files
            showWorkspaceDrawer = true
            showEnvironmentPanel = false
        }
    }

    func openArtifactFile(_ path: String) {
        let lower = path.lowercased()
        if lower.hasSuffix(".html") || lower.hasSuffix(".htm") || lower.hasSuffix(".svg") {
            let urlStr = URL(fileURLWithPath: path).absoluteString
            drawerRequestedBrowserURL = urlStr
            withAnimation(ClaudeMotion.panel) {
                activeDrawerTool = .browser
                showWorkspaceDrawer = true
                showEnvironmentPanel = false
            }
        } else {
            openFileInDrawer(path)
        }
    }

    func selectAdjacentTab(delta: Int) {
        guard !tabs.isEmpty, let idx = activeTabIndex else { return }
        let next = (idx + delta + tabs.count) % tabs.count
        selectTab(at: next)
    }

    /// Messages per page: the newest page when a session opens, one more page each time the
    /// reader reaches the top.
    static let transcriptPage = 300

    struct TranscriptResp: Decodable, Sendable {
        let messages: [TranscriptMessage]
        let has_more: Bool?
        var target_id: String? = nil
    }

    /// The request goes out at once on a background task, so it overlaps whatever the main thread
    /// renders next (a new tab's first layout took 25-45 ms before the request was even sent).
    private func startTranscriptFetch(projectId: String, sessionId: String, around: String? = nil) -> Task<TranscriptResp, Error> {
        if around == nil, let early = StartupBox.shared.takeTranscript(sessionId) { return early }
        let client = self.client
        let page = Self.transcriptPage
        return Task.detached {
            SwitchTrace.mark("tx-ask")
            var req: [String: Any] = [
                "op": "get_transcript",
                "project_id": projectId,
                "session_id": sessionId,
                "tail_limit": page
            ]
            // History search: the window from 30 records before this one to the end (docs/SEARCH.md).
            if let around { req["around_uuid"] = around }
            return try await client.request(req, as: TranscriptResp.self)
        }
    }

    func loadTranscriptForTab(
        tabId: String,
        projectId: String,
        sessionId: String,
        fetch: Task<TranscriptResp, Error>? = nil,
        revealAround: (uuid: String, query: String?, terms: [String], snippet: String?)? = nil
    ) async {
        do {
            let resp = try await (fetch ?? startTranscriptFetch(projectId: projectId, sessionId: sessionId)).value
            SwitchTrace.mark("tx-answer")
            if let idx = tabs.firstIndex(where: { $0.id == tabId || $0.sessionId == sessionId }) {
                tabs[idx].messages = resp.messages
                tabs[idx].hasOlderMessages = resp.has_more ?? false
                tabs[idx].isLoadingTranscript = false
                if let r = revealAround {
                    // Use the daemon's resolved `target_id` (maps later streamed record uuids to
                    // the merged TranscriptMessage.id that FeedBuilder actually emits).
                    SearchReveal.shared.ask(
                        sessionId: sessionId,
                        uuid: resp.target_id ?? r.uuid,
                        query: r.query,
                        terms: r.terms,
                        snippet: r.snippet
                    )
                }
                BootClock.mark("transcript-loaded")
            }
        } catch {
            if let idx = tabs.firstIndex(where: { $0.id == tabId || $0.sessionId == sessionId }) {
                tabs[idx].isLoadingTranscript = false
                tabs[idx].errorBanner = "Failed to load transcript: \(error.localizedDescription)"
            }
        }
    }

    /// The page before the oldest loaded message, prepended. Only messages older than the first
    /// loaded one are taken from the answer, so live messages and a running turn are untouched.
    /// A larger tail is re-read from the end (the daemon widens its read window), which keeps the
    /// daemon stateless; the cost is one parse of the tail per page.
    func loadOlderMessages(tabId: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }), let sid = tabs[idx].sessionId,
              tabs[idx].hasOlderMessages, !tabs[idx].isLoadingOlder,
              let firstId = tabs[idx].messages.first?.id else { return }
        tabs[idx].isLoadingOlder = true
        let projectId = tabs[idx].projectId
        let want = tabs[idx].messages.count + Self.transcriptPage
        Task {
            let resp = try? await client.request([
                "op": "get_transcript", "project_id": projectId, "session_id": sid, "tail_limit": want
            ], as: TranscriptResp.self)
            guard let i = tabs.firstIndex(where: { $0.id == tabId }) else { return }
            tabs[i].isLoadingOlder = false
            guard let resp, let cut = resp.messages.firstIndex(where: { $0.id == firstId }) else {
                tabs[i].hasOlderMessages = false
                return
            }
            if cut > 0 { tabs[i].messages.insert(contentsOf: resp.messages[..<cut], at: 0) }
            tabs[i].hasOlderMessages = (resp.has_more ?? false) || false
            if cut == 0 { tabs[i].hasOlderMessages = false }
        }
    }

    func refreshGitStatus(tabId: String, cwd: String) async {
        if let st = try? await client.request(["op": "git_status", "cwd": cwd], as: GitStatusInfo.self) {
            if let idx = tabs.firstIndex(where: { $0.id == tabId }) {
                tabs[idx].gitStatus = st
            }
        }
    }

    func refreshEnvironment(tabId: String, cwd: String, projectId: String) async {
        if let env = try? await client.request([
            "op": "get_environment",
            "cwd": cwd,
            "project_id": projectId
        ], as: EnvironmentInfo.self) {
            if let idx = tabs.firstIndex(where: { $0.id == tabId }) {
                tabs[idx].envInfo = env
            }
        }
    }

    func fetchAutocompleteFiles(query: String) async {
        guard let cwd = activeTab?.cwd else { return }
        struct FilesResp: Decodable { let files: [String] }
        if let resp = try? await client.request(["op": "list_files", "cwd": cwd, "query": query], as: FilesResp.self) {
            autocompleteFiles = resp.files
        }
    }

    /// `skipHost` sends a slash command to the CLI although the host table has a row for it
    /// (`/advisor <model>`, `/add-dir <path>`: Claude.app's `argsToCli`).
    func dispatchMessage(tabIndex idx: Int, text: String, images: [ImageAttachmentPayload], skipHost: Bool = false) {
        guard idx < tabs.count else { return }
        if !skipHost, images.isEmpty, runHostSlash(text, tabIndex: idx) { return }
        let tabId = tabs[idx].id
        let sid = tabs[idx].sessionId
        let forkSource = tabs[idx].forkFromSessionId
        let isFork = (sid == nil && forkSource != nil)
        let cwd = tabs[idx].cwd
        let model = tabs[idx].model
        let effort = tabs[idx].effort
        let permMode = tabs[idx].permissionMode

        var blocks: [ContentBlock] = images.map { .image(mediaType: $0.mediaType, data: $0.data) }
        if !text.isEmpty {
            blocks.append(.text(text))
        }
        let localMsg = TranscriptMessage(
            id: "local-\(UUID().uuidString)",
            role: "user",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            model: nil,
            parentToolUseId: nil,
            blocks: blocks
        )
        tabs[idx].messages.append(localMsg)
        if tabs[idx].sessionId == nil && forkSource == nil {
            tabs[idx].title = String(text.prefix(48))
        }
        tabs[idx].streamingBlocks = []
        tabs[idx].status = .running
        tabs[idx].errorBanner = nil
        tabs[idx].forkFromSessionId = nil

        let imgPayload: [[String: String]] = images.map {
            ["media_type": $0.mediaType, "data": $0.data]
        }

        var req: [String: Any] = [
            "op": "send_message",
            "cwd": cwd,
            "text": text,
            "images": imgPayload,
            "model": model,
            "effort": effort,
            "permission_mode": permMode,
            "fast_mode": tabs[idx].fastMode
        ]
        if let sid {
            req["session_id"] = sid
        } else if isFork, let fs = forkSource {
            req["session_id"] = fs
            req["fork_session"] = true
            req["client_tab_id"] = tabId
        } else {
            req["client_tab_id"] = tabId
        }

        Task {
            struct SendResp: Decodable { let session_id: String }
            do {
                _ = try await client.request(req, as: SendResp.self)
            } catch {
                if let i = tabs.firstIndex(where: { $0.id == tabId || $0.sessionId == sid }) {
                    tabs[i].status = .error
                    tabs[i].errorBanner = error.localizedDescription
                }
            }
        }
    }

    func interruptActiveTab() {
        guard let tab = activeTab else { return }
        let key = tab.sessionId ?? tab.id
        Task {
            _ = try? await client.request(["op": "interrupt", "session_id": key], as: JSONValue.self)
        }
    }

    func hibernateActiveTab() {
        guard let tab = activeTab else { return }
        let key = tab.sessionId ?? tab.id
        Task {
            _ = try? await client.request(["op": "hibernate_session", "session_id": key, "force": true], as: JSONValue.self)
            await refreshSessionsList()
        }
    }

    func hibernateSession(sessionId: String) {
        Task {
            _ = try? await client.request(["op": "hibernate_session", "session_id": sessionId, "force": true], as: JSONValue.self)
            await refreshSessionsList()
        }
    }

    func respondToPermission(tabId: String, perm: PendingPermission, allow: Bool, always: Bool = false) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let sid = tabs[idx].sessionId ?? tabs[idx].id
        tabs[idx].pendingPermissions.removeAll { $0.requestId == perm.requestId }

        let encoder = JSONEncoder()
        let inputObj: Any = (try? JSONSerialization.jsonObject(with: encoder.encode(perm.input))) ?? [:]
        var req: [String: Any] = [
            "op": "respond_permission",
            "session_id": sid,
            "request_id": perm.requestId,
            "tool_use_id": perm.toolUseId,
            "behavior": allow ? "allow" : "deny",
            "updated_input": inputObj
        ]
        if allow && always, let sugg = perm.permissionSuggestions,
           let suggObj = try? JSONSerialization.jsonObject(with: encoder.encode(sugg)) {
            req["updated_permissions"] = suggObj
        }
        if !allow {
            req["message"] = "Denied by user in ClaudeNative"
        }

        Task {
            _ = try? await client.request(req, as: JSONValue.self)
        }
    }

    func tabIndex(for sessionId: String) -> Int? {
        tabs.firstIndex(where: { $0.sessionId == sessionId || $0.id == sessionId })
    }

    /// Test copy only (PerfProbe): feed an event the way the daemon connection does.
    func simulate(_ event: DaemonEventPayload) { receive(event) }

    /// Token deltas arrive faster than frames, and every applied delta re-evaluates the feed, the
    /// composer and the sidebar (tabs is one published array). Deltas of the same block that
    /// arrive within one frame are joined and applied once; any other event first applies the
    /// pending text, so the order the daemon sent is the order the state sees.
    private func receive(_ event: DaemonEventPayload) {
        guard case .streamDelta(let sid, let parent, let kind, let block, let text) = event else {
            flushDeltas()
            syncStreamText()
            handleDaemonEvent(event)
            return
        }
        if var p = pendingDelta, p.sid == sid, p.parent == parent, p.kind == kind, p.block == block {
            p.text += text
            pendingDelta = p
        } else {
            flushDeltas()
            pendingDelta = (sid, parent, kind, block, text)
        }
        if !deltaFlushScheduled {
            deltaFlushScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                self?.deltaFlushScheduled = false
                self?.flushDeltas()
            }
        }
    }

    /// Writes the live text of StreamText into the tabs (before any event that is not a delta, so
    /// every other handler sees the full text).
    private func syncStreamText() {
        let all = StreamText.shared.drain()
        for (tabId, ex) in all {
            guard let i = tabs.firstIndex(where: { $0.id == tabId }) else { continue }
            for (block, e) in ex {
                if let b = tabs[i].streamingBlocks.lastIndex(where: { $0.blockIndex == block }),
                   tabs[i].streamingBlocks[b].text.utf8.count == e.base {
                    tabs[i].streamingBlocks[b].text += e.text
                }
            }
        }
    }

    private func flushDeltas() {
        guard let p = pendingDelta else { return }
        pendingDelta = nil
        handleDaemonEvent(.streamDelta(sessionId: p.sid, parentToolUseId: p.parent, deltaKind: p.kind, blockIndex: p.block, text: p.text))
    }

    func handleDaemonEvent(_ event: DaemonEventPayload) {
        switch event {
        case .sessionBound(let clientTabId, let sessionId, let projectId, let cwd):
            if let t = terminals.removeValue(forKey: clientTabId) { terminals[sessionId] = t }
            if let idx = tabs.firstIndex(where: { $0.id == clientTabId }) {
                let wasActive = activeTabId == clientTabId
                let updated = tabs[idx]
                let rebound = OpenTab(
                    id: sessionId,
                    sessionId: sessionId,
                    projectId: projectId,
                    cwd: cwd,
                    title: updated.title,
                    messages: updated.messages,
                    streamingBlocks: updated.streamingBlocks,
                    status: updated.status,
                    pid: updated.pid,
                    model: updated.model,
                    effort: updated.effort,
                    permissionMode: updated.permissionMode,
                    fastMode: updated.fastMode,
                    pendingPermissions: updated.pendingPermissions,
                    subagentStatus: updated.subagentStatus,
                    gitStatus: updated.gitStatus,
                    envInfo: updated.envInfo,
                    contextTokens: updated.contextTokens,
                    queuedMessages: updated.queuedMessages
                )
                DraftStore.shared.move(from: clientTabId, to: sessionId)
                tabs[idx] = rebound
                if wasActive {
                    activeTabId = sessionId
                }
            }
            Task { await refreshSessionsList() }

        case .compactStatus(let sid, let compacting):
            if let idx = tabIndex(for: sid) {
                if compacting { if tabs[idx].compactingSince == nil { tabs[idx].compactingSince = Date() } } else { tabs[idx].compactingSince = nil }
            }

        case .sessionStatus(let sid, let status, let pid, let model, let pm):
            if status == .hibernated || status == .error { bgTasks.settleRunning(session: sid) }
            if let idx = tabIndex(for: sid) {
                // A process that ended mid-turn leaves no stream behind it: its half-written text
                // would otherwise stay on screen as if Claude were still typing.
                if status == .hibernated || status == .error { tabs[idx].streamingBlocks = [] }
                tabs[idx].status = status
                tabs[idx].pid = pid
                if let model { tabs[idx].model = model }
                if let pm { tabs[idx].permissionMode = pm }
            }
            if let sIdx = sessions.firstIndex(where: { $0.sessionId == sid }), sessions[sIdx].status != status {
                sessions[sIdx].status = status
            }
            Task {
                if let info = try? await client.request(["op": "get_info"], as: DaemonInfo.self) {
                    setDaemonInfo(info)
                }
            }

        case .contentBlockStart(let sid, let parentToolUseId, let blockIndex, let blockType, let toolId, let toolName):
            guard parentToolUseId == nil else { return }
            if let idx = tabIndex(for: sid) {
                tabs[idx].streamingBlocks.append(StreamingBlockSnapshot(
                    blockIndex: blockIndex,
                    blockType: blockType,
                    text: "",
                    toolId: toolId,
                    toolName: toolName
                ))
            }

        case .streamDelta(let sid, let parentToolUseId, let deltaKind, let blockIndex, let text):
            guard parentToolUseId == nil else { return }
            if let idx = tabIndex(for: sid) {
                if let bIdx = tabs[idx].streamingBlocks.lastIndex(where: { $0.blockIndex == blockIndex }) {
                    // Live text goes to StreamText: only the feed re-renders per token.
                    StreamText.shared.append(tabId: tabs[idx].id, block: blockIndex,
                                             base: tabs[idx].streamingBlocks[bIdx].text.utf8.count, text)
                } else {
                    tabs[idx].streamingBlocks.append(StreamingBlockSnapshot(
                        blockIndex: blockIndex,
                        blockType: deltaKind == "thinking" ? "thinking" : "text",
                        text: text,
                        toolId: nil,
                        toolName: nil
                    ))
                }
            }

        case .messageComplete(let sid, let msg):
            if let idx = tabIndex(for: sid) {
                if msg.role == "user" && msg.blocks.allSatisfy({
                    if case .toolResult = $0 { return false }
                    return true
                }) {
                    // The CLI echoes every user message it takes in (--replay-user-messages): ours
                    // come back with the uuid we sent and replace the local copy; anything else
                    // (a message from the phone through Remote Control) is new and shows up.
                    acceptEchoedUserMessage(msg, tabIndex: idx)
                    return
                }
                if msg.role == "assistant" && msg.parentToolUseId == nil && !tabs[idx].streamingBlocks.isEmpty {
                    tabs[idx].streamingBlocks.removeAll()
                }
                let box = tabs[idx].transcript
                box.appendOrUpdate(msg)
            }

        case .permissionRequest(let sid, let req):
            if let idx = tabIndex(for: sid) {
                if !tabs[idx].pendingPermissions.contains(where: { $0.requestId == req.requestId }) {
                    tabs[idx].pendingPermissions.append(req)
                }
                if activeTabId != tabs[idx].id || !NSApp.isActive {
                    sendLocalNotification(
                        title: "Permission needed · \(tabs[idx].title)",
                        body: "\(req.displayName ?? req.toolName) wants to run"
                    )
                }
            }
            if let sIdx = sessions.firstIndex(where: { $0.sessionId == sid }) {
                sessions[sIdx].hasPendingPermission = true
            }

        case .permissionResolved(let sid, let reqId):
            if let idx = tabIndex(for: sid) {
                tabs[idx].pendingPermissions.removeAll { $0.requestId == reqId }
            }
            if let sIdx = sessions.firstIndex(where: { $0.sessionId == sid }) {
                sessions[sIdx].hasPendingPermission = false
            }

        case .turnComplete(let sid, let isError, let durationMs, let costUsd, _):
            if let idx = tabIndex(for: sid) {
                if tabs[idx].status == .running || tabs[idx].status == .starting {
                    tabs[idx].status = isError ? .error : .idle
                }
                tabs[idx].streamingBlocks.removeAll()
                tabs[idx].subagentStatus = nil
                tabs[idx].lastDurationMs = durationMs
                tabs[idx].lastCostUsd = costUsd
                if activeTabId != tabs[idx].id {
                    tabs[idx].hasUnreadCompletion = true
                }
                if !NSApp.isActive || activeTabId != tabs[idx].id {
                    sendLocalNotification(
                        title: isError ? "Claude error" : "Claude finished · \(tabs[idx].title)",
                        body: durationMs.map { String(format: "Done in %.1fs", Double($0) / 1000.0) } ?? "Turn completed"
                    )
                }
                let tabId = tabs[idx].id
                let cwd = tabs[idx].cwd
                afterTurnRefresh(tabId: tabId)
                if !isError {
                    AutoResumeStore.shared.clearRateLimit(sessionId: sid)
                }
                Task {
                    await refreshGitStatus(tabId: tabId, cwd: cwd)
                    await refreshSessionsList()
                }
            }

        case .subagentUpdate(let sid, let subtype, let summary, let payload):
            bgTasks.apply(session: sid, subtype: subtype, payload: payload)
            if let idx = tabIndex(for: sid) {
                tabs[idx].subagentStatus = summary
            }

        case .sessionError(let sid, let msg):
            if let idx = tabIndex(for: sid) {
                tabs[idx].errorBanner = msg
                tabs[idx].status = .error
            }

        case .metadataUpdated(let info):
            setDaemonInfo(info)

        case .commandLifecycle(let sid, let commandUuid, let state):
            handleCommandLifecycle(sessionId: sid, commandUuid: commandUuid, state: state)

        case .rateLimit(let sid, let info):
            handleRateLimitEvent(info, sessionId: sid)

        case .scheduledResumeUpdate(let sid, let status, let schedule, let error):
            handleScheduledResumeUpdate(sessionId: sid, status: status, schedule: schedule, error: error)

        case .sessionHolder(let sid, let holder, let queued):
            applyHolder(sessionId: sid, holder: holder, queued: queued)

        case .transcriptChanged(let sid):
            reloadHeldTranscript(sessionId: sid)

        case .remoteControl(let sid, let info):
            remoteControl[sid] = info
        case .terminal(let sid, let tabId, let data, let tabsJSON, let show):
            applyTerminalEvent(sessionId: sid, tabId: tabId, data: data, tabsJSON: tabsJSON, show: show)
        case .sessionMoved(let sid, let cwd, let projectId, let error):
            applySessionMoved(sessionId: sid, cwd: cwd, projectId: projectId, error: error)
        case .hostToolCall(let callId, let sid, let server, let tool, let args, let secs):
            handleHostToolCall(callId: callId, sessionId: sid, server: server, tool: tool, argsJSON: args, timeoutSecs: secs)
        case .sessionTitle(let sid, let title):
            guard !title.isEmpty else { break }
            if let i = sessions.firstIndex(where: { $0.sessionId == sid }) { sessions[i].title = title }
            for i in tabs.indices where tabs[i].sessionId == sid { tabs[i].title = title }
        case .sessionSettings(let sid, let model, let effort, let mode, let fast):
            // The tab shows and sends what the other session set, as Claude.app's composer does.
            for i in tabs.indices where tabs[i].sessionId == sid {
                if let model { tabs[i].model = model }
                if let effort { tabs[i].effort = effort }
                if let mode { tabs[i].permissionMode = mode }
                if let fast { tabs[i].fastMode = fast }
            }
        }
    }

    private func requestNotificationPermission() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func sendLocalNotification(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}


extension AppState {
    /// A binding to one property (views hold AppState through @Environment, which has no `$`).
    func binding<T>(_ kp: ReferenceWritableKeyPath<AppState, T>) -> Binding<T> {
        Binding(get: { self[keyPath: kp] }, set: { self[keyPath: kp] = $0 })
    }
}
