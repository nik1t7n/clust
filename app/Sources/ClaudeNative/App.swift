import AppKit
import SwiftUI

final class ClaudeNativeAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for win in sender.windows {
                win.makeKeyAndOrderFront(nil)
            }
        }
        sender.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct ClaudeNativeApp: App {
    @NSApplicationDelegateAdaptor(ClaudeNativeAppDelegate.self) private var appDelegate
    @State private var state = AppState()

    init() {
        BootClock.mark("app-init")
        ClaudeFonts.registerBundledFonts()
        BootClock.mark("fonts")
        RenderAudit.scheduleIfRequested()
        TestHooks.applyIfRequested()
        UpdateRelaunch.install()
        ClickTrace.install()
        BootClock.mark("hooks")
        // A background test copy stays an accessory app that never activates; promoting it here
        // is what used to pull the owner onto the test window.
        if !TestHooks.enabled {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    var body: some Scene {
        WindowGroup("Clust") {
            MainWindowView()
                .onAppear { BootClock.mark("window-appear"); state.applyAppearance() }
                .environment(state)
                .frame(minWidth: 700 * state.uiZoom, idealWidth: 1380, minHeight: 480 * state.uiZoom, idealHeight: 860) // zoom:raw - 700 x 480 CSS px (840 x 580 pt at Claude.app's 1.2 zoom)
        }
        .defaultSize(width: 1380, height: 860)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    state.showSettingsSheet.toggle()
                }
                .keyboardShortcut(",", modifiers: .command)

                Button("Keyboard Shortcuts") {
                    state.showShortcutsSheet.toggle()
                }
                .keyboardShortcut("/", modifiers: .command)
            }

            CommandGroup(replacing: .newItem) {
                Button("New Session") {
                    state.openNewTab()
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("New Tab") {
                    state.openNewTab()
                }
                .keyboardShortcut("t", modifiers: .command)

                Button("Open Folder…") {
                    state.pickFolderForNewTab()
                }
                .keyboardShortcut("o", modifiers: .command)

                Divider()

                Button("Close Tab") {
                    if let id = state.activeTabId {
                        state.closeTab(id: id)
                    }
                }
                .keyboardShortcut("w", modifiers: .command)
            }

            CommandGroup(after: .toolbar) {
                Divider()
                Button(FeedBench.shared.engine == .appkit ? "Use Classic Feed" : "Use Fast Feed") {
                    FeedBench.shared.choose(FeedBench.shared.engine == .appkit ? .swiftui : .appkit)
                }
                Button("Toggle Sidebar") {
                    withAnimation(ClaudeMotion.panel) {
                        state.showSidebar.toggle()
                    }
                }
                .keyboardShortcut("b", modifiers: .command)

                Button("Toggle Environment Panel") {
                    state.toggleEnvironmentPanel()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("Changes") {
                    state.toggleWorkspaceDrawer(tool: .changes)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button("Browser") {
                    state.toggleWorkspaceDrawer(tool: .browser)
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])

                Button("Files") {
                    state.toggleWorkspaceDrawer(tool: .files)
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Button("Terminal") {
                    state.toggleWorkspaceDrawer(tool: .terminal)
                }
                .keyboardShortcut("j", modifiers: .command)

                Button("Side Chat (Fork)") {
                    state.forkActiveSession()
                }
                .keyboardShortcut(";", modifiers: .command)

                Divider()
                Button("Zoom In") { state.zoomIn() }
                    .keyboardShortcut("=", modifiers: .command)
                Button("Zoom Out") { state.zoomOut() }
                    .keyboardShortcut("-", modifiers: .command)
                Button("Actual Size") { state.resetZoom() }
                    .keyboardShortcut("0", modifiers: .command)

                Divider()
                ForEach(AppAppearanceMode.allCases) { mode in
                    Button("Theme: \(mode.label)") {
                        state.appearanceMode = mode
                    }
                }
            }

            CommandMenu("Navigation") {
                Button("Quick Switcher") {
                    state.showQuickSwitcher.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Search") {
                    state.switcherOpensMessages = true
                    state.showQuickSwitcher = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button("Find in Session") {
                    SessionFindModel.shared.open(for: state.activeTab?.sessionId)
                }
                .keyboardShortcut("f", modifiers: .command)

                Divider()

                Button("Back") {
                    state.navigateBack()
                }
                .keyboardShortcut("[", modifiers: .command)

                Button("Forward") {
                    state.navigateForward()
                }
                .keyboardShortcut("]", modifiers: .command)

                Divider()

                ForEach(1...9, id: \.self) { num in
                    Button("Tab \(num)") {
                        state.selectTab(at: num - 1)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(num)")), modifiers: .command)
                }
            }

            CommandMenu("Session") {
                Button("Interrupt Generation") {
                    // Esc reaches this menu item before any view, so it stops the innermost thing:
                    // a dictation in progress first (keeping its text), the turn otherwise.
                    if Dictation.shared.phase != .idle { Dictation.shared.cancel() } else { state.interruptActiveTab() }
                }
                .keyboardShortcut(.escape, modifiers: [])

                Button("Hibernate Active Worker") {
                    state.hibernateActiveTab()
                }
                .keyboardShortcut("h", modifiers: [.command, .option])

                Button("Refresh Sessions") {
                    Task { await state.refreshSessionsList() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Start Dictation") {
                    state.toggleDictation()
                }
                .keyboardShortcut("d", modifiers: .command)
            }
        }
    }
}
