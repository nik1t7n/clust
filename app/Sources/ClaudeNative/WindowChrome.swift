import AppKit
import SwiftUI

/// Window buttons (traffic lights) placed the way Claude.app places them, and the space the
/// title rows must leave for them.
///
/// Claude.app (Electron main, `hRc`/`cRc`): the button group's top-left is
/// `round((v + 6) * zoom - 6)` for v = x 16.5 and y 16.5 + (titleRowCenter - 24) CSS px,
/// where 6 is half the 12 px button and `titleRowCenter` is `windowControlsTitleRowCenter`
/// in config.json (default 24, range 16...32). Electron then centers the buttons in a title
/// bar container of height `buttonHeight + 2 * y` and keeps the system spacing between them.
/// The renderer reserves `--df-traffic-light-spacer` for them, and in full screen, where macOS
/// hides the buttons, the spacer is 0.
///
/// `spacer` is measured from the real button frames after layout, so it follows the macOS
/// version's button size and spacing instead of a constant.
@MainActor
final class WindowChrome: ObservableObject {
    static let shared = WindowChrome()

    @Published private(set) var isFullScreen = false
    /// Right edge of the window button group in points (0 in full screen).
    @Published private(set) var spacer: CGFloat = 74  // measured points // zoom:raw

    private(set) weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []

    /// Read once per launch: relayout runs on every live-resize step and must not touch disk.
    private static let cachedTitleRowCenter: CGFloat = readTitleRowCenter()
    static func titleRowCenter() -> CGFloat { cachedTitleRowCenter }

    private static func readTitleRowCenter() -> CGFloat {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/config.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let c = obj["windowControlsTitleRowCenter"] as? Double, c >= 16, c <= 32 else { return 24 }
        return CGFloat(c)
    }

    func attach(_ win: NSWindow) {
        guard window !== win else { relayout(); return }
        window = win
        FeedFreeze.shared.watch(win)
        observers.forEach(NotificationCenter.default.removeObserver)
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
        ]
        observers = names.map { name in
            nc.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWindow.willEnterFullScreenNotification { self?.setFullScreen(true) }
                    if name == NSWindow.willExitFullScreenNotification { self?.setFullScreen(false) }
                    self?.relayout()
                }
            }
        }
        relayout()
    }

    private func setFullScreen(_ on: Bool) {
        if isFullScreen != on { isFullScreen = on }
    }

    func relayout() {
        guard let win = window,
              let close = win.standardWindowButton(.closeButton),
              let mini = win.standardWindowButton(.miniaturizeButton),
              let zoom = win.standardWindowButton(.zoomButton),
              let bar = close.superview, let container = bar.superview else { return }
        let fs = win.styleMask.contains(.fullScreen)
        setFullScreen(fs)
        if fs {
            if spacer != 0 { spacer = 0 }
            return
        }
        let z = UIZoom.factor
        let half: CGFloat = 6  // CSS px, Electron formula // zoom:raw
        let px = { (v: CGFloat) -> CGFloat in max(0, ((v + half) * z - half).rounded()) }
        let x = px(16.5)
        let y = px(16.5 + (Self.titleRowCenter() - 24))
        let buttonH = close.frame.height
        let gap = mini.frame.minX - close.frame.minX
        let height = buttonH + 2 * y

        var cf = container.frame
        cf.size.height = height
        cf.origin.y = win.frame.height - height
        container.frame = cf
        bar.frame = container.bounds
        for (i, b) in [close, mini, zoom].enumerated() {
            b.setFrameOrigin(NSPoint(x: x + CGFloat(i) * gap, y: (height - buttonH) / 2))
        }
        let measured = zoom.frame.maxX
        if abs(spacer - measured) > 0.5 { spacer = measured }
    }
}

/// Gives WindowChrome the hosting window once the view is in one.
struct WindowChromeAttacher: NSViewRepresentable {
    /// Fills what it is offered; without this SwiftUI asks AppKit's constraint engine for a fitting
    /// size on every layout pass (5 percent of a resize frame across the window's representables).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { if let w = v.window { WindowChrome.shared.attach(w) } }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { if let w = nsView.window { WindowChrome.shared.attach(w) } }
    }
}
