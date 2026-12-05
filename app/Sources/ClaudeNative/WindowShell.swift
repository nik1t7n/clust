import AppKit
import Combine
import SwiftUI

/// The window shell on AppKit (stage 5 of docs/perf/appkit-migration.md; reasons and measurements in
/// docs/perf/appkit-shell.md).
///
/// From first principles: the window is five areas that change for different reasons (sidebar, title
/// and tab bars, feed and composer, two right panels). One SwiftUI root held all of them, so a state
/// change in the feed re-laid out the whole window (15 percent of a resize frame, 15-30 ms per row
/// toggle), and opening a panel ran SwiftUI layout for every frame of the animation. Here
/// 1. each area is its own NSHostingView (`PaneHost`) in one AppKit container, so a change lays out
///    only the pane that changed;
/// 2. the container computes every frame by arithmetic, once per change, and opening or closing a pane
///    is a Core Animation translation on its layer: zero layout per frame, the render server does the
///    work;
/// 3. the center column keeps its old width while a pane opens (the panel slides over it) and takes
///    the new width once at the end, so the feed re-wraps once instead of per frame; when a pane
///    closes the column widens at the start, once;
/// 4. a pane that is not shown has an empty root view, so it costs nothing when state changes.
struct ShellRepresentable: NSViewRepresentable {
    let state: AppState

    func makeNSView(context: Context) -> ShellView { ShellView(state: state) }
    func updateNSView(_ v: ShellView, context: Context) {}
    /// Fills whatever it is offered (answering here keeps SwiftUI from asking AppKit's constraint engine).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShellView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 1380, height: proposal.height ?? 860) // zoom:raw
    }
}

/// A pane: an NSHostingView that never negotiates its size (the shell sets its frame) and whose root
/// is empty while the pane is not shown.
final class PaneHost: NSHostingView<AnyView> {
    private let content: (PaneHost) -> AnyView
    private(set) var isLive = false
    weak var shell: NSView?

    init(_ content: @escaping (PaneHost) -> AnyView) {
        self.content = content
        super.init(rootView: AnyView(EmptyView()))
        sizingOptions = []
        safeAreaRegions = []
    }
    required init(rootView: AnyView) { fatalError() }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }

    func setLive(_ on: Bool) {
        guard on != isLive else { return }
        isLive = on
        rootView = on ? content(self) : AnyView(EmptyView())
    }
}

/// A pane whose height follows its content (the title bar, banners, breadcrumbs and tab strip).
final class HeaderHost: NSHostingView<AnyView> {
    var onResize: () -> Void = {}
    weak var shell: NSView?
    init() {
        super.init(rootView: AnyView(EmptyView()))
        sizingOptions = [.intrinsicContentSize]
        safeAreaRegions = []
    }
    required init(rootView: AnyView) { fatalError() }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }
    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onResize()
    }
}

/// A 1 px line.
private final class LineView: NSView {
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = ClaudeTheme.borderSubtleNS.cgColor }
    }
}

/// The invisible strip on the left edge that peeks the sidebar while it is folded.
private final class HoverStrip: NSView {
    weak var state: AppState?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseEntered(with event: NSEvent) { state?.setHoveringSidebarTrigger(true) }
    override func mouseExited(with event: NSEvent) { state?.setHoveringSidebarTrigger(false) }
}

/// The floating peek sidebar: rounded, bordered, with a shadow (a clip view inside a shadow view).
private final class PeekView: NSView {
    weak var state: AppState?
    let clip = NSView()
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    init(content: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.shadowOpacity = 0.36
        layer?.shadowRadius = 22.z
        layer?.shadowOffset = CGSize(width: 4.z, height: -8.z)
        layer?.masksToBounds = false
        clip.wantsLayer = true
        clip.layer?.cornerRadius = 12.z
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.layer?.borderWidth = 1
        addSubview(clip)
        clip.addSubview(content)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    static var leftGap: CGFloat { 8.z }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return clip.frame.contains(local) ? super.hitTest(point) : nil
    }

    override func layout() {
        super.layout()
        let gap = Self.leftGap
        let card = NSRect(x: gap, y: 0, width: max(0, bounds.width - gap), height: bounds.height)
        clip.frame = card
        clip.subviews.first?.frame = clip.bounds
        layer?.shadowOffset = CGSize(width: 4.z, height: (layer?.contentsAreFlipped() ?? false) ? 8.z : -8.z)
        layer?.shadowPath = CGPath(roundedRect: card, cornerWidth: 12.z, cornerHeight: 12.z, transform: nil)
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            clip.layer?.borderColor = ClaudeTheme.borderMediumNS.cgColor
            layer?.shadowColor = NSColor.black.cgColor
        }
    }

    override func mouseEntered(with event: NSEvent) { state?.setHoveringPeekSidebar(true) }
    override func mouseExited(with event: NSEvent) { state?.setHoveringPeekSidebar(false) }
}

@MainActor
final class ShellView: NSView {
    let state: AppState

    /// What decides which panes exist.
    private struct Model: Equatable {
        var sidebar: Bool
        var env: Bool
        var drawer: Bool
        var peek: Bool
        var strip: Bool
        var hud: Bool
    }

    /// Frames of the panes in shell coordinates (top-left origin); nil = not shown.
    private struct Frames {
        var sidebar, divSidebar, header, feed, divEnv, env, divDrawer, drawer, peek, strip, hud: NSRect?
    }

    private let sidebar: PaneHost
    private let header: HeaderBarView
    private let feed: PaneHost
    private let env: PaneHost
    private let drawer: PaneHost
    private let hud: HeaderHost
    private let peekContent: PaneHost
    private let peek: PeekView
    private let strip = HoverStrip()
    private let divSidebar = LineView(), divEnv = LineView(), divDrawer = LineView()

    private var model: Model
    private var frames = Frames()
    private var headerHeight: CGFloat = 45.z
    private var animating = false
    private var animGen = 0
    private var placed = false
    private var cancellables = Set<AnyCancellable>()
    private var lastWidth: CGFloat = 0
    private var registered = false

    override var isFlipped: Bool { true }

    init(state: AppState) {
        self.state = state
        func pane(_ v: some View, _ host: PaneHost) -> AnyView {
            AnyView(v.paneRoot(state))
        }
        sidebar = PaneHost { pane(SidebarColumn(), $0) }
        header = HeaderBarView(state: state)
        feed = PaneHost { pane(FeedPane(), $0) }
        env = PaneHost { pane(EnvironmentPane(), $0) }
        drawer = PaneHost { pane(WorkspaceDrawerPane(), $0) }
        peekContent = PaneHost { pane(SidebarView(isPeekOverlay: true), $0) }
        hud = HeaderHost()
        peek = PeekView(content: peekContent)
        model = Model(sidebar: state.showSidebar, env: false, drawer: false, peek: false, strip: false, hud: false)
        super.init(frame: .zero)
        for h in [sidebar, feed, env, drawer, peekContent] { h.shell = self }
        hud.shell = self
        hud.rootView = AnyView(ZoomHud().paneRoot(state))

        wantsLayer = true
        peek.state = state
        strip.state = state
        for v in [sidebar, divSidebar, feed, header, divEnv, env, divDrawer, drawer, strip, hud, peek] as [NSView] {
            addSubview(v)
            v.isHidden = true
        }
        // Layer-backed panes: the shell animates their layers.
        for v in [sidebar, header, feed, env, drawer, hud, peek, divSidebar, divEnv, divDrawer] as [NSView] { v.wantsLayer = true }
        Observe.values({ ShellMetrics.shared.headerHeight }) { [weak self] _ in self?.headerResized() }
        hud.onResize = { [weak self] in self?.needsLayout = true }

        Observe.values({ [weak self] in self?.readModel() ?? Model(sidebar: false, env: false, drawer: false, peek: false, strip: false, hud: false) }) { [weak self] m in
            self?.modelChanged(m)
        }
        SidebarWidth.shared.$css.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.needsLayout = true
        }.store(in: &cancellables)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: model

    private func readModel() -> Model {
        let hasTab = state.activeTabId != nil
        return Model(sidebar: state.showSidebar,
                     env: state.showEnvironmentPanel && hasTab,
                     drawer: state.showWorkspaceDrawer && hasTab,
                     peek: !state.showSidebar && state.isPeekingSidebar,
                     strip: !state.showSidebar,
                     hud: state.showZoomHud)
    }

    private var narrow: Bool { bounds.width < 1160.z }

    private func modelChanged(_ m: Model) {
        let old = model
        guard m != old || !placed else { return }
        model = m
        // Claude.app's responsive collapse on narrow windows (< 1160 px): the sidebar and the right
        // panels do not stay open together.
        if narrow && placed {
            if m.sidebar && !old.sidebar {
                state.isPeekingSidebar = false
                if state.showEnvironmentPanel || state.showWorkspaceDrawer {
                    state.showEnvironmentPanel = false
                    state.showWorkspaceDrawer = false
                }
            } else if (m.env && !old.env) || (m.drawer && !old.drawer), m.sidebar {
                state.showSidebar = false
            }
        } else if m.sidebar && !old.sidebar {
            state.isPeekingSidebar = false
        }
        guard placed else { return }
        place(animated: window != nil)
    }

    // MARK: layout

    override func layout() {
        super.layout()
        if abs(bounds.width - lastWidth) > 0.5 {
            lastWidth = bounds.width
            let w = bounds.width
            Task { @MainActor in
                ShellMetrics.shared.windowWidth = w
                if self.narrow && self.state.showSidebar && (self.state.showEnvironmentPanel || self.state.showWorkspaceDrawer) {
                    self.state.showEnvironmentPanel = false
                    self.state.showWorkspaceDrawer = false
                }
            }
        }
        guard !animating else { return }
        if !placed {
            placed = true
            model = readModel()
            feed.setLive(true)
        }
        headerResized()
        place(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && !registered {
            registered = true
            TestHooks.register(state)
        }
    }

    private func headerResized() {
        let h = max(ShellMetrics.shared.headerHeight, 45.z)
        if abs(h - headerHeight) > 0.5 {
            headerHeight = h
            needsLayout = true
        }
    }

    private func targetFrames(_ m: Model) -> Frames {
        let W = bounds.width, H = bounds.height
        var f = Frames()
        let line: CGFloat = 1
        let sw = SidebarWidth.shared.css.z
        var left: CGFloat = 0
        if m.sidebar {
            f.sidebar = NSRect(x: 0, y: 0, width: sw, height: H)
            f.divSidebar = NSRect(x: sw, y: 0, width: line, height: H)
            left = sw + line
        }
        var right = W
        if m.drawer {
            let room = W - left - (m.env ? (W < 1000.z ? 276.z : 312.z) + line : 0) - line - 420.z
            let dw = max(0, min(540.z, max(360.z, room)))
            f.drawer = NSRect(x: right - dw, y: 0, width: dw, height: H)
            f.divDrawer = NSRect(x: right - dw - line, y: 0, width: line, height: H)
            right -= dw + line
        }
        if m.env {
            let ew = W < 1000.z ? 276.z : 312.z
            f.env = NSRect(x: right - ew, y: 0, width: ew, height: H)
            f.divEnv = NSRect(x: right - ew - line, y: 0, width: line, height: H)
            right -= ew + line
        }
        let cw = max(0, right - left)
        f.header = NSRect(x: left, y: 0, width: cw, height: headerHeight)
        f.feed = NSRect(x: left, y: headerHeight, width: cw, height: max(0, H - headerHeight))
        if m.peek { f.peek = NSRect(x: 0, y: 46.z, width: sw + PeekView.leftGap, height: max(200.z, H - 54.z)) }
        if m.strip { f.strip = NSRect(x: 0, y: 44.z, width: PeekView.leftGap, height: max(100.z, H - 44.z)) }
        if m.hud {
            let s = hud.intrinsicContentSize
            let size = NSSize(width: max(s.width, 60.z), height: max(s.height, 30.z))
            f.hud = NSRect(x: W - size.width - 4.z, y: 40.z, width: size.width, height: size.height)
        }
        return f
    }

    private var slots: [(view: NSView, kp: WritableKeyPath<Frames, NSRect?>, side: Int)] {
        // side: -1 slides from the left edge, +1 from the right edge, 0 is the center column, 2 does not move.
        [(sidebar, \.sidebar, -1), (divSidebar, \.divSidebar, -1), (header, \.header, 0), (feed, \.feed, 0),
         (divEnv, \.divEnv, 1), (env, \.env, 1), (divDrawer, \.divDrawer, 1), (drawer, \.drawer, 1),
         (peek, \.peek, -1), (strip, \.strip, 2), (hud, \.hud, 2)]
    }

    /// Puts every pane where it belongs: at once, or with a Core Animation slide. The frames are final
    /// before the animation starts (one layout); the render server interpolates the layers.
    private func place(animated: Bool) {
        let new = targetFrames(model)
        let old = frames
        frames = new
        let W = bounds.width
        var hold: [(NSView, NSRect)] = []
        var hide: [NSView] = []
        let dur = DT.T.cdsDurBase
        let e = DT.E.cdsEaseOut
        let timing = CAMediaTimingFunction(controlPoints: Float(e.x1), Float(e.y1), Float(e.x2), Float(e.y2))

        for s in slots {
            let n = new[keyPath: s.kp], o = old[keyPath: s.kp]
            let v = s.view
            guard let n else {
                if animated, let o, s.side == -1 || s.side == 1 {
                    // Closing: stays where it was, slides out, hides at the end.
                    v.frame = o
                    v.isHidden = false
                    slide(v, from: 0, to: s.side < 0 ? -o.maxX - 30.z : (W - o.minX) + 30.z, opening: false, dur: dur, timing: timing)
                    hide.append(v)
                } else {
                    v.isHidden = true
                }
                continue
            }
            v.isHidden = false
            var frame = n
            if animated, s.side != 2 {
                if let o {
                    let shift = o.minX - n.minX
                    if s.side == 0 && n.width < o.width - 0.5 {
                        // Center column while it shrinks: old width until the slide ends, then one re-wrap.
                        frame.size.width = o.width
                        hold.append((v, n))
                    }
                    if abs(shift) > 0.5 { slide(v, from: shift, to: 0, opening: nil, dur: dur, timing: timing) }
                } else {
                    // Opening: slides in from its edge.
                    slide(v, from: s.side < 0 ? -n.maxX - 30.z : (W - n.minX) + 30.z, to: 0, opening: true, dur: dur, timing: timing)
                }
            }
            v.frame = frame
        }

        // Live content follows what is shown (a hidden pane's root is empty).
        sidebar.setLive(new.sidebar != nil || (animated && old.sidebar != nil))
        env.setLive(new.env != nil || (animated && old.env != nil))
        drawer.setLive(new.drawer != nil || (animated && old.drawer != nil))
        peekContent.setLive(new.peek != nil || (animated && old.peek != nil))

        for h in [sidebar, env, drawer, peekContent] where h.isLive { h.layoutSubtreeIfNeeded(); h.needsDisplay = true }
        animGen &+= 1
        if animated && (!hold.isEmpty || !hide.isEmpty) {
            animating = true
            let gen = animGen
            DispatchQueue.main.asyncAfter(deadline: .now() + dur + 0.02) { [weak self] in
                guard let self, self.animGen == gen else { return }
                self.animating = false
                for (v, f) in hold { v.frame = f }   // the one re-wrap
                for v in hide { v.layer?.removeAllAnimations(); v.isHidden = true }
                self.sidebar.setLive(self.frames.sidebar != nil)
                self.env.setLive(self.frames.env != nil)
                self.drawer.setLive(self.frames.drawer != nil)
                self.peekContent.setLive(self.frames.peek != nil)
                self.needsLayout = true
            }
        } else {
            animating = false
        }
        needsDisplay = true
    }

    /// An additive translation from `from` to `to` points on the pane's layer. `opening` adds a fade in
    /// (true) or out (false); nil is a plain move.
    private func slide(_ v: NSView, from: CGFloat, to: CGFloat, opening: Bool?, dur: TimeInterval, timing: CAMediaTimingFunction) {
        guard let layer = v.layer else { return }
        let a = CABasicAnimation(keyPath: "transform.translation.x")
        a.fromValue = from
        a.toValue = to
        a.duration = dur
        a.timingFunction = timing
        a.isAdditive = true
        if opening == false { a.fillMode = .forwards; a.isRemovedOnCompletion = false }
        layer.add(a, forKey: "shell.slide")
        if let opening {
            let o = CABasicAnimation(keyPath: "opacity")
            o.fromValue = opening ? 0 : 1
            o.toValue = opening ? 1 : 0
            o.duration = dur
            o.timingFunction = timing
            if !opening { o.fillMode = .forwards; o.isRemovedOnCompletion = false }
            layer.add(o, forKey: "shell.fade")
        }
    }
}
