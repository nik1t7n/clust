import AppKit

/// Tells clauded which sessions are on screen, so their processes are never reaped.
///
/// Why (2026-12-06 audit, docs/re/16): the daemon ended any idle process after 120 s, the tab in
/// front included, and hopping back paid a cold resume and a cold prompt cache. Claude.app's
/// WarmLifecycle (main `index.chunk-BxfjynEb.js`, `armOnTurnComplete: "when-hidden"`) never ends a
/// visible tab's process and ends a hidden one after 15 minutes idle. The report goes out when the
/// tab in front changes, when the window is shown or hidden, and every two minutes (the daemon
/// forgets a report older than ten, so a crashed app does not pin its processes).
@MainActor
final class VisibleSessions {
    static let shared = VisibleSessions()
    private weak var state: AppState?
    private var last: [String]? = nil
    private var lastSent = Date.distantPast
    private var timer: Timer?

    func start(_ state: AppState) {
        guard self.state == nil else { return }
        self.state = state
        let nc = NotificationCenter.default
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in VisibleSessions.shared.report() }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in
            Task { @MainActor in VisibleSessions.shared.report(force: true) }
        }
        report(force: true)
    }

    /// The session in front, when a window showing it is on screen.
    private func current() -> [String] {
        guard let state, !NSApp.isHidden,
              NSApp.windows.contains(where: { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) && $0.canBecomeMain }),
              let sid = state.activeSessionId else { return [] }
        return [sid]
    }

    func report(force: Bool = false) {
        guard let state else { return }
        let ids = current()
        guard force || ids != last else { return }
        last = ids
        lastSent = Date()
        let client = state.client
        Task { _ = try? await client.request(["op": "set_visible_sessions", "session_ids": ids], as: JSONValue.self) }
    }
}
