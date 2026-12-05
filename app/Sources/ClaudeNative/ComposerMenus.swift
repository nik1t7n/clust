import AppKit
import SwiftUI

// MARK: - Composer menus on AppKit
//
// Claude.app's composer pickers are Base UI popups: no arrow, right edge aligned to the trigger,
// opening upward with a small gap. Each menu here is one view (surface + rows) that the composer
// puts in the window's overlay layer (`CMenuLayer`), so it is never clipped by the composer. The
// views are rebuilt from the state they show (`rebuild()`), which the composer calls when that state
// changes while the menu is open. Data comes from ComposerStore (`pickerModels`, permission modes,
// plan and context usage); nothing is listed here by hand.

@MainActor
protocol ComposerMenuContext: AnyObject {
    var state: AppState { get }
    var tabId: String { get }
    var currentTab: OpenTab? { get }
    func closeMenu()
    /// The menu changed size: put it back against its trigger.
    func menuResized()
}

/// A menu view: fixed size once built.
@MainActor
class ComposerMenuView: CView {
    unowned let ctx: ComposerMenuContext
    init(ctx: ComposerMenuContext) {
        self.ctx = ctx
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    func rebuild() {}
    /// The part that hangs from its trigger. Whatever opens beside it (a flyout) never moves it: a row
    /// that slid out from under the pointer would close its own flyout, and the menu would jump up and
    /// down for as long as the pointer stays there (the "More models" bug of 2026-12-05).
    var anchor: NSRect { bounds }
    /// Room above the anchor's top, up to the window edge. A flyout taller than that grows down instead.
    var headroom: CGFloat = .greatestFiniteMagnitude
    /// Places the parts again around the anchor (after `headroom` changed).
    func relayout() {}
    /// Digit shortcuts and the like; true when the key was used.
    func handleKey(_ event: NSEvent) -> Bool { false }
}

// MARK: - Rows

/// One menu row: ghost hover fill, 10 px side padding, 28 px minimum height. `leading` is laid left
/// to right (the first label truncates), `trailing` right to left.
final class CRow: CButton {
    var leading: [NSView] = [] { didSet { sync(oldValue + trailing) } }
    var trailing: [NSView] = [] { didSet { sync(oldValue + leading) } }
    var spacing: CGFloat = 8.z
    var padH: CGFloat = 10.z
    var minHeight: CGFloat = 28.z
    var vPad: CGFloat = 0
    var topAligned = false

    init(radius r: CGFloat = 8.z) {
        super.init(frame: .zero)
        style = .row
        radius = r
    }
    required init?(coder: NSCoder) { fatalError() }

    private func sync(_ old: [NSView]) {
        old.forEach { $0.removeFromSuperview() }
        (leading + trailing).forEach { addSubview($0) }
    }

    private func size(of v: NSView) -> NSSize { naturalSize(v) }

    var contentHeight: CGFloat { (leading + trailing).map { size(of: $0).height }.max() ?? 0 }
    var preferredHeight: CGFloat { max(minHeight, contentHeight + 2 * vPad) }

    override func layout() {
        super.layout()
        var right = bounds.width - padH
        for v in trailing.reversed() {
            let s = size(of: v)
            v.frame = NSRect(x: right - s.width, y: topAligned ? vPad : (bounds.height - s.height) / 2, width: s.width, height: s.height)
            right = v.frame.minX - spacing
        }
        var x = padH
        for v in leading {
            let s = size(of: v)
            let w = min(s.width, max(0, right - x))
            v.frame = NSRect(x: x, y: topAligned ? vPad : (bounds.height - s.height) / 2, width: w, height: s.height)
            x += w + spacing
        }
    }
}

private func checkIcon() -> CIcon {
    CIcon(glyph: .check, px: 16, fallback: "checkmark", color: NSColor(ClaudeTheme.themeAccentText))
}

/// A section title inside a menu ("Mode", "Fast mode"): body text, secondary colour, 28 px tall.
private final class MenuHeader: CView {
    let label: CLabel
    init(_ text: String) {
        label = CLabel(text, role: .body, color: ClaudeTheme.textSecondaryNS)
        super.init(frame: .zero)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }
    static var height: CGFloat { 28.z }
    override func layout() {
        super.layout()
        label.frame = NSRect(x: 10.z, y: (bounds.height - label.size.height) / 2, width: max(0, bounds.width - 20.z), height: label.size.height)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A surface with rows stacked inside (padding 6 px).
@MainActor
private func buildSurface(width: CGFloat, items: [(NSView, CGFloat)]) -> CSurface {
    let s = CSurface()
    let pad = 6.z
    var f = CFlow(x: pad, y: pad, width: width - 2 * pad)
    for (v, h) in items {
        s.addSubview(v)
        f.place(v, height: h)
    }
    s.frame = NSRect(x: 0, y: 0, width: width, height: f.y + pad)
    return s
}

private func dividerItem() -> (NSView, CGFloat) {
    (DividerHost(CDivider(frame: .zero)), CDivider.height)
}

/// Keeps the 1 px line inset 4 px from both sides.
private final class DividerHost: CView {
    let line: CDivider
    init(_ line: CDivider) {
        self.line = line
        super.init(frame: .zero)
        addSubview(line)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        line.frame = NSRect(x: 4.z, y: 4.z, width: max(0, bounds.width - 8.z), height: 1)
    }
}

// MARK: - Model picker

enum ModelSubmenu: Hashable { case effort, more }

final class ModelMenuView: ComposerMenuView {
    var sub: ModelSubmenu?
    private var rowY: [ModelSubmenu: CGFloat] = [:]

    init(ctx: ComposerMenuContext, openEffort: Bool) {
        super.init(ctx: ctx)
        switch ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_OPEN"] {
        case "effort": sub = .effort
        case "more": sub = .more
        default: break
        }
        if openEffort { sub = .effort }
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var mainSurface: CSurface?
    private var flyout: CSurface?
    /// Where the flyout's top wants to be, in the main column's coordinates: level with its row.
    private var flyWant: CGFloat = 0

    override var anchor: NSRect { mainSurface?.frame ?? bounds }

    /// Hovering a row only swaps the flyout: the main column and the row under the pointer stay as
    /// they are (rebuilding them reset their hover and moved them).
    private func setSub(_ s: ModelSubmenu?) {
        guard sub != s else { return }
        sub = s
        buildFlyout()
        relayout()
        ctx.menuResized()
    }

    override func rebuild() {
        subviews.forEach { $0.removeFromSuperview() }
        mainSurface = nil
        flyout = nil
        guard let tab = ctx.currentTab else { return }
        let state = ctx.state
        let models = state.pickerModels
        let selected = ComposerPicker.selected(in: models, raw: tab.model)
        let more = models.filter { !$0.isMain }
        let main = models.filter(\.isMain)
        rowY = [:]

        // Main column.
        let w = 276.z
        var items: [(NSView, CGFloat)] = []
        var y = 6.z
        func add(_ v: NSView, _ h: CGFloat) { items.append((v, h)); y += h }
        for (idx, m) in main.enumerated() {
            let r = modelRow(m, number: idx + 1, selected: selected)
            add(r, r.preferredHeight)
        }
        add(dividerItem().0, CDivider.height)
        if let sel = selected, !sel.effortLevels.isEmpty {
            let r = submenuRow("Effort", value: ComposerPicker.effortLabel(tab.effort), kind: .effort)
            rowY[.effort] = y
            add(r, r.preferredHeight)
            add(dividerItem().0, CDivider.height)
        }
        if !more.isEmpty {
            let r = submenuRow("More models", value: nil, kind: .more)
            rowY[.more] = y
            add(r, r.preferredHeight)
        }
        if let sel = selected, sel.supportsFast {
            if !more.isEmpty { add(dividerItem().0, CDivider.height) }
            let fast = fastSection(tab: tab)
            for (v, h) in fast { add(v, h) }
        }
        let surface = buildSurface(width: w, items: items)
        addSubview(surface)
        mainSurface = surface
        buildFlyout(fade: false)
        relayout()
    }

    /// The flyout column, left of the main one, level with its row.
    private func buildFlyout(fade: Bool = true) {
        flyout?.removeFromSuperview()
        flyout = nil
        guard let sub, let tab = ctx.currentTab else { return }
        let models = ctx.state.pickerModels
        guard let sel = ComposerPicker.selected(in: models, raw: tab.model) else { return }
        var rows: [(NSView, CGFloat)] = []
        switch sub {
        case .effort:
            for level in sel.effortLevels {
                let r = CRow()
                var lead: [NSView] = [CLabel(ComposerPicker.effortLabel(level), role: .body)]
                if let b = sel.effortBadges[level] { lead.append(CBadge(b.message, warning: b.variant == "warning")) }
                r.leading = lead
                if level == tab.effort { r.trailing = [checkIcon()] }
                r.onClick = { [weak self] in
                    self?.ctx.state.setEffortForActiveTab(level)
                    self?.ctx.closeMenu()
                }
                rows.append((r, r.preferredHeight))
            }
        case .more:
            for m in models where !m.isMain {
                let r = CRow()
                var lead: [NSView] = [CLabel(m.name, role: .body)]
                if let b = m.badge { lead.append(CBadge(b.message, warning: b.variant == "warning")) }
                r.leading = lead
                if m.id == sel.id { r.trailing = [checkIcon()] }
                r.onClick = { [weak self] in
                    self?.ctx.state.setModelForActiveTab(m.value)
                    self?.ctx.closeMenu()
                }
                rows.append((r, r.preferredHeight))
            }
        }
        let f = buildSurface(width: sub == .effort ? 236.z : 276.z, items: rows)
        flyWant = (rowY[sub] ?? 0) - 6.z
        addSubview(f)
        flyout = f
        if fade { fadeIn(f) }
    }

    /// The main column keeps its place; the flyout sits level with its row, grows up when it would
    /// pass the main column's bottom (the composer is below), and down only when the window ends above.
    override func relayout() {
        guard let main = mainSurface else { return }
        let gap = 6.z
        var flyTop: CGFloat = 0
        if let fly = flyout {
            flyTop = max(min(flyWant, main.frame.height - fly.frame.height), -headroom)
        }
        let shift = -min(0, flyTop)
        let flyW = flyout.map { $0.frame.width + gap } ?? 0
        main.frame.origin = NSPoint(x: flyW, y: shift)
        flyout?.frame.origin = NSPoint(x: 0, y: flyTop + shift)
        setFrameSize(NSSize(width: flyW + main.frame.width, height: max(main.frame.maxY, flyout?.frame.maxY ?? 0)))
    }

    private func fadeIn(_ v: NSView) {
        v.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DT.T.cdsDurSnap
            v.animator().alphaValue = 1
        }
    }

    private func modelRow(_ m: PickerModel, number: Int, selected: PickerModel?) -> CRow {
        let r = CRow()
        var lead: [NSView] = [CLabel(m.name, role: .body)]
        if let b = m.badge { lead.append(CBadge(b.message)) }
        r.leading = lead
        r.trailing = m.id == selected?.id ? [checkIcon()] : [CLabel("\(number)", role: .body, color: ClaudeTheme.textSecondaryNS)]
        r.onHover = { [weak self] inside in if inside { self?.setSub(nil) } }
        r.onClick = { [weak self] in
            self?.ctx.state.setModelForActiveTab(m.value)
            self?.ctx.closeMenu()
        }
        return r
    }

    private func submenuRow(_ title: String, value: String?, kind: ModelSubmenu) -> CRow {
        let r = CRow()
        r.spacing = 6.z
        r.leading = [CLabel(title, role: .body)]
        var tr: [NSView] = []
        if let value { tr.append(CLabel(value, role: .body, color: ClaudeTheme.textSecondaryNS)) }
        tr.append(CIcon(glyph: .caretRight, px: 16, fallback: "chevron.right"))
        r.trailing = tr
        r.onHover = { [weak self] inside in if inside { self?.setSub(kind) } }
        r.onClick = { [weak self] in self?.setSub(self?.sub == kind ? nil : kind) }
        return r
    }

    /// "Fast mode": a header, a toggle row, or the reason it cannot be turned on (usage credits).
    private func fastSection(tab: OpenTab) -> [(NSView, CGFloat)] {
        let needsCredits = ctx.state.planUsage?.fastModeNeedsCredits ?? false
        var out: [(NSView, CGFloat)] = []
        out.append((MenuHeader("Fast mode"), MenuHeader.height))

        let r = CRow()
        r.vPad = 2.z
        let title = CLabel("Enable fast mode", role: .body, color: needsCredits ? ClaudeTheme.textSecondaryNS : ClaudeTheme.textPrimaryNS)
        var lead: [NSView] = [title]
        if needsCredits {
            // Two lines: the title and the reason.
            lead = [FastTitle(title: title, reason: CLabel("Requires usage credits", role: .body, color: ClaudeTheme.textSecondaryNS))]
        }
        r.leading = lead
        if needsCredits {
            let buy = CButton()
            buy.showsHover = false
            let label = CLabel("Buy credits", role: .footnote, color: ClaudeTheme.accentNS)
            buy.addSubview(label)
            buy.baseFill = ClaudeTheme.accentNS.withAlphaComponent(0.16)
            buy.onLayout = { b in
                label.frame = NSRect(x: 9.z, y: 2.z, width: b.bounds.width - 18.z, height: b.bounds.height - 4.z)
                b.radius = b.bounds.height / 2
            }
            buy.frame.size = NSSize(width: label.size.width + 18.z, height: label.size.height + 4.z)
            buy.onClick = { if let url = URL(string: "https://claude.ai/settings/usage") { NSWorkspace.shared.open(url) } }
            r.trailing = [buy]
            r.isEnabled = false
        } else if tab.fastMode {
            r.trailing = [checkIcon()]
        }
        r.onHover = { [weak self] inside in if inside { self?.setSub(nil) } }
        r.onClick = { [weak self] in self?.ctx.state.setFastModeForActiveTab(!tab.fastMode) }
        out.append((r, r.preferredHeight))
        return out
    }

    /// Digits 1-9 pick the Nth row of the main section (renderer `q1`: `[data-number-key=N]`).
    override func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let ch = event.charactersIgnoringModifiers, ch.count == 1, let n = Int(ch), n >= 1 else { return false }
        let main = ctx.state.pickerModels.filter(\.isMain)
        guard n <= main.count else { return true }
        ctx.state.setModelForActiveTab(main[n - 1].value)
        ctx.closeMenu()
        return true
    }
}

/// Title above its reason, as one leading item.
private final class FastTitle: CView {
    let title: CLabel, reason: CLabel
    init(title: CLabel, reason: CLabel) {
        self.title = title; self.reason = reason
        super.init(frame: .zero)
        addSubview(title); addSubview(reason)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize {
        NSSize(width: max(title.size.width, reason.size.width), height: title.size.height + reason.size.height)
    }
    override func layout() {
        super.layout()
        title.frame = NSRect(x: 0, y: 0, width: bounds.width, height: title.size.height)
        reason.frame = NSRect(x: 0, y: title.size.height, width: bounds.width, height: reason.size.height)
    }
}

// MARK: - Permission mode picker

final class PermissionMenuView: ComposerMenuView {
    static func options(state: AppState, tab: OpenTab) -> [PermissionModeOption] {
        ComposerPicker.permissionModes(
            current: tab.permissionMode, model: state.selectedPickerModel(for: tab),
            bypassAllowed: ComposerPicker.bypassAllowed())
    }

    override init(ctx: ComposerMenuContext) {
        super.init(ctx: ctx)
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func rebuild() {
        subviews.forEach { $0.removeFromSuperview() }
        guard let tab = ctx.currentTab else { return }
        let opts = Self.options(state: ctx.state, tab: tab)
        let w = 316.z
        let rowW = w - 12.z
        var items: [(NSView, CGFloat)] = [(MenuHeader("Mode"), MenuHeader.height)]
        for (idx, o) in opts.enumerated() {
            let r = CRow()
            r.vPad = 3.z
            r.topAligned = true
            let num = CLabel("\(idx + 1)", role: .body, color: ClaudeTheme.textSecondaryNS)
            var tr: [NSView] = [num]
            if o.id == tab.permissionMode { tr.insert(checkIcon(), at: 0) }
            let rightW = tr.map { naturalSize($0).width }.reduce(0, +) + CGFloat(max(0, tr.count - 1)) * 10.z
            let leftW = rowW - 20.z - rightW - 8.z
            let block = PermissionText(label: o.label, badge: o.badge, desc: o.description, width: leftW)
            r.spacing = 10.z
            r.leading = [block]
            r.trailing = tr
            r.onClick = { [weak self] in
                self?.ctx.state.setPermissionModeForActiveTab(o.id)
                self?.ctx.closeMenu()
            }
            items.append((r, max(r.minHeight, block.frame.height + 6.z)))
        }
        let s = buildSurface(width: w, items: items)
        addSubview(s)
        setFrameSize(s.frame.size)
    }

    override func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let ch = event.charactersIgnoringModifiers, ch.count == 1, let n = Int(ch), n >= 1,
              let tab = ctx.currentTab else { return false }
        let opts = Self.options(state: ctx.state, tab: tab)
        guard n <= opts.count else { return true }
        ctx.state.setPermissionModeForActiveTab(opts[n - 1].id)
        ctx.closeMenu()
        return true
    }
}

/// Mode name with its badge, and the description under it.
private final class PermissionText: CView {
    let name: CLabel, badge: CBadge?, desc: CLabel
    init(label: String, badge: String?, desc: String, width: CGFloat) {
        name = CLabel(label, role: .body)
        self.badge = badge.map { CBadge($0) }
        self.desc = CLabel(desc, role: .body, color: ClaudeTheme.textSecondaryNS)
        self.desc.wraps = true
        super.init(frame: .zero)
        addSubview(name)
        if let b = self.badge { addSubview(b) }
        addSubview(self.desc)
        let dh = self.desc.height(forWidth: width)
        frame = NSRect(x: 0, y: 0, width: width, height: name.size.height + dh)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        name.frame = NSRect(x: 0, y: 0, width: name.size.width, height: name.size.height)
        if let b = badge {
            let s = b.intrinsicContentSize
            b.frame = NSRect(x: name.frame.maxX + 8.z, y: (name.size.height - s.height) / 2, width: s.width, height: s.height)
        }
        desc.frame = NSRect(x: 0, y: name.size.height, width: bounds.width, height: bounds.height - name.size.height)
    }
    override var intrinsicContentSize: NSSize { frame.size }
}

// MARK: - Usage ring and its card

/// Plan or context usage as a ring: a track and an arc, the arc animated like Claude.app's
/// `transition-all` (0.3 s, ease-out).
final class CUsageRing: CView {
    private let track = CAShapeLayer(), arc = CAShapeLayer()
    private(set) var percent: Double = -1
    /// CSS px (the bundle's ring svg is 14 with r = 6 and a 2 px stroke), zoomed in layout.
    private let size: CGFloat = 14 // zoom:raw

    override init(frame: NSRect) {
        super.init(frame: frame)
        for l in [track, arc] {
            l.fillColor = nil
            l.lineWidth = 2.z
            layer?.addSublayer(l)
        }
        arc.lineCap = .round
        arc.strokeStart = 0
        arc.strokeEnd = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    private var color: NSColor {
        percent >= 90 ? DT.C.cdsFillDangerNS : (percent >= 75 ? DT.C.cdsFillWarningNS : ClaudeTheme.themeAccentFillNS)
    }

    func set(percent p: Double, animated: Bool) {
        let fresh = percent < 0
        percent = p
        arc.strokeColor = resolved(color)
        let target = CGFloat(min(100, max(0, p)) / 100)
        if animated && !fresh {
            let a = CABasicAnimation(keyPath: "strokeEnd")
            a.fromValue = arc.presentation()?.strokeEnd ?? arc.strokeEnd
            a.toValue = target
            let e = DT.E.cdsEaseOut
            a.duration = 0.3
            a.timingFunction = CAMediaTimingFunction(controlPoints: Float(e.x1), Float(e.y1), Float(e.x2), Float(e.y2))
            arc.add(a, forKey: "strokeEnd")
        }
        arc.strokeEnd = target
    }

    override func appearanceDidChange() {
        track.strokeColor = resolved(DT.C.cdsBorderStrongNS)
        arc.strokeColor = resolved(color)
    }

    override func layout() {
        super.layout()
        let d = size.z, stroke = 2.z
        let r = (d - stroke) / 2
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        // Start at 12 o'clock, clockwise (the view is flipped, so angles run the other way round).
        let path = CGMutablePath()
        path.addArc(center: c, radius: r, startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: false)
        for l in [track, arc] {
            l.frame = bounds
            l.path = path
            l.lineWidth = stroke
        }
        track.strokeColor = resolved(DT.C.cdsBorderStrongNS)
        arc.strokeColor = resolved(color)
    }
}

/// What a card or tooltip says about usage; the data of ComposerStore, text of Claude.app.
enum UsageCard {
    static func compact(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    /// c030972c1 `un`: today "Resets at 3:30 PM" (hour numeric, minute numeric), another day
    /// "Resets Thu, Dec 4, 3:30 PM" (weekday short, month short, day numeric, time).
    static func resetLabel(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        if Calendar.current.isDateInToday(d) {
            f.dateFormat = "h:mm a"
            return "Resets at \(f.string(from: d))"
        }
        f.dateFormat = "EEE, MMM d, h:mm a"
        return "Resets \(f.string(from: d))"
    }

    /// c080e4a8b `Xr`/`Zr`: tokens left before auto-compact, two significant digits, "soon" under 30K.
    static func autoCompactHint(_ c: ContextUsage) -> String? {
        guard c.isAutoCompactEnabled, let t = c.autoCompactThreshold else { return nil }
        let left = t - c.totalTokens
        if left < 30_000 { return "Auto-compacts soon" }
        let unit = Int(pow(10, Double(String(left).count - 2)))
        let f = NumberFormatter(); f.numberStyle = .decimal; f.locale = Locale(identifier: "en_US")
        return "\(f.string(from: NSNumber(value: left / unit * unit)) ?? "") until auto-compact"
    }

    /// Category swatches follow the CLI's own kinds; used categories cycle through the accent roles.
    static func dot(_ c: ContextCategory, _ ctx: ContextUsage) -> NSColor {
        switch c.kind {
        case "free": return DT.C.cdsBorderStrongNS
        case "buffer", "deferred": return DT.C.cdsBorderStrongerNS
        default:
            let used = ctx.categories.filter { $0.kind == "used" }
            let i = used.firstIndex(where: { $0.id == c.id }) ?? 0
            let palette = [DT.C.cdsFillAccentNS, DT.C.cdsFillWarningNS, DT.C.cdsTextSuccessNS, DT.C.cdsTextProNS, DT.C.cdsFillDangerNS]
            return palette[i % palette.count]
        }
    }
}

/// Click card of the ring: plan windows, then the context breakdown.
final class UsageCardView: ComposerMenuView {
    override init(ctx: ComposerMenuContext) {
        super.init(ctx: ctx)
        rebuild()
        ctx.state.refreshContextUsage(tabId: ctx.tabId, allowProbe: true)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func bar(_ pct: Double, width: CGFloat) -> CView {
        let track = CView()
        track.fill = DT.C.cdsBorderStrongNS
        track.radius = 2.z
        let f = CView()
        f.fill = pct >= 90 ? DT.C.cdsFillDangerNS : (pct >= 75 ? DT.C.cdsFillWarningNS : ClaudeTheme.themeAccentFillNS)
        f.radius = 2.z
        track.addSubview(f)
        f.frame = NSRect(x: 0, y: 0, width: width * CGFloat(min(100, max(0, pct)) / 100), height: 4.z)
        return track
    }

    /// A label on the left and one on the right of the same line.
    private func pair(_ l: CLabel, _ r: CLabel?, width: CGFloat) -> CView {
        let v = CView()
        v.addSubview(l)
        let h = max(l.size.height, r?.size.height ?? 0)
        var lw = width
        if let r {
            v.addSubview(r)
            r.frame = NSRect(x: width - r.size.width, y: (h - r.size.height) / 2, width: r.size.width, height: r.size.height)
            lw = max(0, width - r.size.width - 8.z)
        }
        l.frame = NSRect(x: 0, y: (h - l.size.height) / 2, width: min(l.size.width, lw), height: l.size.height)
        v.frame = NSRect(x: 0, y: 0, width: width, height: h)
        return v
    }

    override func rebuild() {
        subviews.forEach { $0.removeFromSuperview() }
        let state = ctx.state
        let w = 320.z, inner = w - 12.z - 20.z
        var items: [(NSView, CGFloat)] = []
        func add(_ v: NSView) { items.append((v, v.frame.height)) }
        let secondary = ClaudeTheme.textSecondaryNS
        if let plan = state.planUsage {
            for l in plan.limits {
                let box = CView()
                var y: CGFloat = 0
                let head = pair(CLabel(l.label, role: .footnote), CLabel("\(Int(l.percent.rounded()))% used", role: .footnote, color: secondary), width: inner)
                box.addSubview(head); head.frame.origin = NSPoint(x: 0, y: y); y += head.frame.height + 4.z
                let b = bar(l.percent, width: inner)
                box.addSubview(b); b.frame = NSRect(x: 0, y: y, width: inner, height: 4.z); y += 4.z
                if let r = l.resetsAt {
                    y += 4.z
                    let rl = CLabel(UsageCard.resetLabel(r), role: .caption, color: secondary)
                    box.addSubview(rl); rl.frame = NSRect(x: 0, y: y, width: inner, height: rl.size.height); y += rl.size.height
                }
                box.frame = NSRect(x: 0, y: 0, width: inner, height: y)
                add(box)
            }
        }
        if let ctxU = state.contextUsage[ctx.tabId] {
            if state.planUsage != nil {
                let d = CView(); d.fill = ClaudeTheme.borderSubtleNS
                d.frame = NSRect(x: 0, y: 0, width: inner, height: 1)
                add(d)
            }
            add(pair(CLabel("Context window", role: .footnote),
                     CLabel("\(UsageCard.compact(ctxU.totalTokens)) of \(UsageCard.compact(ctxU.maxTokens)) \u{00B7} \(Int(ctxU.percentage.rounded()))%", role: .footnote, color: secondary), width: inner))
            for c in ctxU.categories where c.tokens > 0 {
                let row = CView()
                let dot = CView(); dot.fill = UsageCard.dot(c, ctxU); dot.radius = 4.z
                let name = CLabel(c.name, role: .caption, color: secondary)
                let tok = CLabel(UsageCard.compact(c.tokens), role: .caption, color: secondary)
                let h = max(name.size.height, 8.z)
                row.addSubview(dot); row.addSubview(name); row.addSubview(tok)
                dot.frame = NSRect(x: 0, y: (h - 8.z) / 2, width: 8.z, height: 8.z)
                tok.frame = NSRect(x: inner - tok.size.width, y: (h - tok.size.height) / 2, width: tok.size.width, height: tok.size.height)
                name.frame = NSRect(x: 16.z, y: (h - name.size.height) / 2, width: max(0, inner - 16.z - tok.size.width - 8.z), height: name.size.height)
                row.frame = NSRect(x: 0, y: 0, width: inner, height: h)
                add(row)
            }
            if ctxU.isAutoCompactEnabled, let t = ctxU.autoCompactThreshold {
                add(pair(CLabel("Auto-compact at", role: .caption, color: secondary), CLabel(UsageCard.compact(t), role: .caption, color: secondary), width: inner))
            }
        } else if state.planUsage == nil {
            let l = CLabel("Loading usage", role: .footnote, color: secondary)
            l.frame = NSRect(x: 0, y: 0, width: inner, height: l.size.height)
            add(l)
        }
        if let tab = state.tabs.first(where: { $0.id == ctx.tabId }),
           let sid = tab.sessionId, !sid.isEmpty, !sid.hasPrefix("tab-") {
            let armed = AutoResumeStore.shared.schedules[sid]
            let reset = state.nextKnownResetDate(for: sid)
            if armed != nil || reset != nil {
                let d = CView(); d.fill = ClaudeTheme.borderSubtleNS
                d.frame = NSRect(x: 0, y: 0, width: inner, height: 1)
                add(d)
                let row = CRow()
                row.padH = 6.z
                let titleText: String
                if let armed {
                    titleText = "Cancel auto-resume (\(AutoResumeStore.formatTargetTime(armed.resumeDate)))"
                } else if let reset {
                    titleText = "Auto-resume at \(AutoResumeStore.formatTargetTime(reset.addingTimeInterval(AutoResumeStore.resetBufferSeconds)))"
                } else {
                    titleText = "Schedule auto-resume"
                }
                row.leading = [
                    CIcon(glyph: .clock, px: 16, fallback: "clock", color: armed != nil ? DT.C.cdsTextDangerNS : DT.C.cdsTextAccentNS),
                    CLabel(titleText, role: .footnote, color: ClaudeTheme.textPrimaryNS)
                ]
                row.onClick = { [weak ctx] in
                    if armed != nil {
                        state.cancelAutoResume(sessionId: sid)
                    } else {
                        state.armAutoResumeForTab(tab)
                    }
                    ctx?.closeMenu()
                }
                row.frame = NSRect(x: 0, y: 0, width: inner, height: row.preferredHeight)
                add(row)
            }
        }
        // Surface, 6 px padding, then the card's own 10 px padding.
        let s = CSurface()
        var y = 6.z + 10.z
        for (v, h) in items {
            s.addSubview(v)
            v.frame = NSRect(x: 6.z + 10.z, y: y, width: inner, height: h)
            y += h + 10.z
        }
        y = max(y - 10.z, 6.z + 10.z) + 10.z + 6.z
        s.frame = NSRect(x: 0, y: 0, width: w, height: y)
        addSubview(s)
        setFrameSize(s.frame.size)
        ctx.menuResized()
    }
}
