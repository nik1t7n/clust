import AppKit
import SwiftUI

/// Holds the transcript column at its width while the sidebar is dragged or the window is
/// live-resized, and lets it re-wrap once when the gesture ends.
///
/// Why (2026-12-03, owner's 240 MB session, 300 rows, tools/ax/t.sh sbench): when a drag made the
/// column narrower or wider, every built row re-wrapped its text on every frame; with a chat
/// scrolled through once that was 55-70 ms per frame (p95), a visible stutter. With the column
/// held, a frame only moves the sidebar and re-centres the column; the one re-wrap happens when
/// the hand stops. Native apps do the same during live resize (AppKit's `inLiveResize`,
/// `preservesContentDuringLiveResize`). When the window is wide enough the column never changes
/// width anyway (740 css px), so nothing differs there.
@MainActor
final class FeedFreeze: ObservableObject {
    static let shared = FeedFreeze()
    /// Non-nil while a gesture runs: the column width to keep.
    @Published private(set) var heldWidth: CGFloat?
    /// The column width of the last unheld layout (written by the column layout).
    var lastWidth: CGFloat = 0
    private var reasons: Set<String> = []
    private var idleEnd: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    /// A gesture step. `until` ends the hold by itself after that much quiet, for gestures
    /// without a reliable end event (sidebar drags from several places, tests).
    func hold(_ reason: String, until quiet: TimeInterval? = nil) {
        reasons.insert(reason)
        if heldWidth == nil, lastWidth > 0 { heldWidth = lastWidth }
        idleEnd?.cancel()
        if let quiet {
            let w = DispatchWorkItem { [weak self] in self?.release(reason) }
            idleEnd = w
            DispatchQueue.main.asyncAfter(deadline: .now() + quiet, execute: w)
        }
    }

    func release(_ reason: String) {
        reasons.remove(reason)
        if reasons.isEmpty, heldWidth != nil { heldWidth = nil }
    }

    /// Window live resize: AppKit says when it starts and ends.
    func watch(_ window: NSWindow) {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { FeedFreeze.shared.hold("window") }
        })
        observers.append(nc.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { FeedFreeze.shared.release("window") }
        })
    }
}
