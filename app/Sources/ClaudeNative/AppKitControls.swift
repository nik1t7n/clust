import AppKit
import SwiftUI

// MARK: - AppKit controls of the feed
//
// Why (2026-12-04, docs/perf/tooltips.md): buttons inside AppKit feed rows used to be little SwiftUI
// views in their own NSHostingViews. Every such seam lost something: the tooltip centre (environment
// stops at a hosting view, so the system bubble showed, misdrawn), and the answer's action bar never
// appeared because its hover lived in a SwiftUI @State nothing set. These are the same controls drawn
// by AppKit: one button type, one copy button, one bar, hover and tooltips straight from AppKit.

/// Fades a view's alpha with a CSS timing (Claude's tokens).
@MainActor
func feedFade(_ v: NSView, to alpha: CGFloat, duration: TimeInterval, delay: TimeInterval = 0,
              curve e: (x1: Double, y1: Double, x2: Double, y2: Double)) {
    guard abs(v.alphaValue - alpha) > 0.001 else { return }
    NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = duration
        ctx.timingFunction = CAMediaTimingFunction(controlPoints: Float(e.x1), Float(e.y1), Float(e.x2), Float(e.y2))
        ctx.allowsImplicitAnimation = true
        if delay > 0 {
            // A delayed reveal: an opacity animation that starts later (the bar shows after a beat).
            v.alphaValue = alpha
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = v.layer?.presentation()?.opacity ?? 0
            a.toValue = Float(alpha)
            a.beginTime = CACurrentMediaTime() + delay
            a.duration = duration
            a.fillMode = .backwards
            a.timingFunction = ctx.timingFunction
            v.layer?.add(a, forKey: "reveal")
        } else {
            v.layer?.removeAnimation(forKey: "reveal")
            v.animator().alphaValue = alpha
        }
    }
}

/// `ClaudeIconButtonStyle` in AppKit: a square ghost button with a Claude glyph, secondary at rest and
/// primary on hover, press or when active.
class CIconButton: CButton {
    let icon: CIcon
    let side: CGFloat
    var label: String { didSet { setAccessibilityLabel(label) } }
    /// Claude.app's ghost Button inks its icon text-primary (the `ghost`/`secondary` variant classes).
    /// Only buttons that add `text-secondary hover:text-primary` are quiet: a tab's close, the
    /// message action bar. false = the plain ghost button.
    var quiet = true { didSet { updateFill() } }

    convenience init(glyph: CI, fallback: String, label: String, px: CGFloat = 14, side: CGFloat = DT.L.cdsHControlXs,
                     radius r: CGFloat = DT.L.radiusMd) {
        self.init(icon: CIcon(glyph: glyph, px: px, fallback: fallback), label: label, side: side, radius: r)
    }

    init(icon: CIcon, label: String, side: CGFloat, radius r: CGFloat) {
        self.icon = icon
        self.side = side
        self.label = label
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        style = .icon
        radius = r
        addSubview(icon)
        setAccessibilityLabel(label)
        onHover = { [weak self] _ in self?.updateFill() }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    override func layout() {
        super.layout()
        icon.frame = bounds
    }

    override func updateFill() {
        super.updateFill()
        // The title row's buttons are text-primary always, the disabled ink when unavailable.
        if style == .title {
            alphaValue = 1
            let c = isEnabled ? ClaudeTheme.textPrimaryNS : DT.C.cdsTextButtonDisabledNS
            if icon.color != c { icon.color = c }
            return
        }
        let strong = !quiet || hovering || isActive || pressed
        let c = strong ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textSecondaryNS
        if icon.color != c { icon.color = c }
    }

    func setGlyph(_ g: CI, fallback: String) {
        icon.glyph = g
        icon.symbol = fallback
        icon.needsDisplay = true
    }
}

/// `ClaudeCopyButton` in AppKit: copies, shows a check and "Copied" for 1.2 s.
final class CCopyButton: CIconButton {
    var text: () -> String = { "" }
    private var restLabel = ""
    private var generation = 0

    init(label: String, compact: Bool = true) {
        restLabel = label
        super.init(icon: CIcon(glyph: .copy, px: compact ? 14 : 16, fallback: "doc.on.doc"), label: label,
                   side: compact ? DT.L.cdsHControlXs : DT.L.cdsHControlSm, radius: DT.L.radiusMd)
        tip = CTip(text: label)
        onClick = { [weak self] in self?.copy() }
    }
    required init?(coder: NSCoder) { fatalError() }

    func setLabel(_ label: String) {
        restLabel = label
        if generation == 0 || !copied { self.label = label; tip = CTip(text: label) }
    }

    private(set) var copied = false

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(), forType: .string)
        setCopied(true)
        generation += 1
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, mine == self.generation else { return }
            self.setCopied(false)
        }
    }

    private func setCopied(_ on: Bool) {
        copied = on
        setGlyph(on ? .check : .copy, fallback: on ? "checkmark" : "doc.on.doc")
        label = on ? "Copied" : restLabel
        tip = CTip(text: label)
        if hovering { refreshTip() }
    }
}

// MARK: - Message action bar

/// What a message's action bar shows. Plain data, so the row decides how it looks and behaves.
struct FeedBar {
    enum Item {
        case copy(label: String, text: () -> String)
        /// `enabled` and `detail` are read when the bar is revealed (Edit depends on whether Claude works).
        case button(glyph: CI, fallback: String, label: String, detail: () -> String? = { nil },
                    enabled: () -> Bool = { true }, run: () -> Void)
        case time(String)
    }
    enum Reveal {
        /// Under a user bubble: fades with `fade` on hover.
        case user
        /// Under an answer: Claude's message-actions reveal (in after a beat, out at once).
        case answer
    }
    var items: [Item]
    var reveal: Reveal
}

/// The bar view: buttons in a row, 2 pt apart, hidden at rest and revealed by the row's hover.
@MainActor
final class FeedActionBar: NSView {
    override var isFlipped: Bool { true }
    private var bar: FeedBar?
    private var views: [NSView] = []
    private var checks: [(CIconButton, FeedBar.Item)] = []
    private(set) var naturalWidth: CGFloat = 0
    private(set) var revealed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ b: FeedBar) {
        bar = b
        views.forEach { $0.removeFromSuperview() }
        views = []
        checks = []
        let gap = 2.z
        var x: CGFloat = b.reveal == .answer ? 2.z : 0
        for item in b.items {
            switch item {
            case .copy(let label, let text):
                let c = CCopyButton(label: label)
                c.text = text
                c.frame.origin = NSPoint(x: x, y: 0)
                views.append(c)
                x += c.side + gap
            case .button(let glyph, let fallback, let label, _, _, let run):
                let btn = CIconButton(glyph: glyph, fallback: fallback, label: label)
                btn.onClick = { [weak btn] in
                    guard let btn, btn.alphaValue > 0.5 else { return }
                    run()
                }
                btn.frame.origin = NSPoint(x: x, y: 0)
                views.append(btn)
                checks.append((btn, item))
                x += btn.side + gap
            case .time(let ts):
                x += DT.L.cdsPadSm - gap
                let l = CLabel(ts, role: .caption, color: ClaudeTheme.textSecondaryNS)
                let s = l.size
                l.frame = NSRect(x: x, y: floor((DT.L.cdsHControlXs - s.height) / 2), width: ceil(s.width), height: ceil(s.height))
                views.append(l)
                x += ceil(s.width) + gap
            }
        }
        views.forEach(addSubview)
        naturalWidth = max(0, x - gap)
        refresh()
        revealed = false
        alphaValue = 0
    }

    /// Reads the live parts again (Edit's availability and its tooltip line).
    func refresh() {
        for (btn, item) in checks {
            guard case .button(_, _, let label, let detail, let enabled, _) = item else { continue }
            let on = enabled()
            btn.alphaValue = on ? 1 : 0.4
            btn.tip = CTip(text: label, detail: detail())
        }
    }

    func setRevealed(_ on: Bool, animated: Bool = true) {
        guard on != revealed, let bar else { return }
        revealed = on
        if on { refresh() }
        guard animated else { alphaValue = on ? 1 : 0; return }
        switch bar.reveal {
        case .user:
            feedFade(self, to: on ? 1 : 0, duration: DT.T.cdsDurFast, curve: DT.E.cdsEaseOut)
        case .answer:
            feedFade(self, to: on ? 1 : 0,
                     duration: on ? DT.T.cdsMessageActionsRevealInDuration : DT.T.cdsMessageActionsRevealOutDuration,
                     delay: on ? DT.T.cdsMessageActionsRevealInDelay : 0,
                     curve: on ? DT.E.cdsMessageActionsRevealInEase : DT.E.cdsMessageActionsRevealOutEase)
        }
    }

    /// For tests: the buttons by label.
    var buttons: [CIconButton] { views.compactMap { $0 as? CIconButton } }
}

// MARK: - Run in background

/// `RunInBackgroundButton` in AppKit, at the end of a live Bash run's header: shown while the call is
/// the running turn's and has no background task, "Working..." while the request is out.
@MainActor
final class FeedRunInBackgroundButton: CButton {
    struct Target: Equatable {
        let tabId: String
        let toolUseId: String
    }
    private let label = CLabel("Run in background", role: .footnote, color: ClaudeTheme.textSecondaryNS)
    private(set) var target: Target?
    private weak var state: AppState?
    private var generation = 0
    private var busy = false { didSet { label.text = busy ? "Working\u{2026}" : "Run in background"; onSize?() } }
    /// The row lays the button out again when it shows, hides or changes width.
    var onSize: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        style = .ghost
        radius = DT.L.cdsRadius
        addSubview(label)
        tip = CTip(text: "Run in background")
        setAccessibilityLabel("Run in background")
        onClick = { [weak self] in self?.run() }
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(label.size.width) + 16.z, height: DT.L.cdsHControlXs)
    }

    override func layout() {
        super.layout()
        let s = label.size
        label.frame = NSRect(x: 8.z, y: floor((bounds.height - s.height) / 2), width: ceil(s.width), height: ceil(s.height))
    }

    func bind(_ t: Target?, state: AppState?) {
        guard t != target || state !== self.state else { return }
        target = t
        self.state = state
        busy = false
        generation += 1
        let mine = generation
        guard let t, let state else { isHidden = true; onSize?(); return }
        Observe.values({ [weak self, weak state] () -> Bool in
            guard let self, let state, self.generation == mine,
                  let tab = state.tabs.first(where: { $0.id == t.tabId }) else { return false }
            return RunInBackgroundButton.offered(state: state, tab: tab, toolUseId: t.toolUseId)
        }) { [weak self] on in
            guard let self, self.generation == mine, self.isHidden == on else { return }
            self.isHidden = !on
            self.onSize?()
        }
    }

    private func run() {
        guard !busy, let t = target, let state, let sid = state.tabs.first(where: { $0.id == t.tabId })?.sessionId else { return }
        busy = true
        isEnabled = false
        Task { @MainActor [weak self] in
            await state.backgroundRunningTool(session: sid, toolUseId: t.toolUseId)
            self?.busy = false
            self?.isEnabled = true
        }
    }
}
