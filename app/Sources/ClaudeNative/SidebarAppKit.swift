import AppKit
import Combine
import SwiftUI

/// The sidebar's session list on AppKit (stage 4 of docs/perf/appkit-migration.md; reasons and
/// measurements in docs/perf/appkit-shell.md).
///
/// From first principles: a status change of one session changes one dot. The SwiftUI list
/// re-diffed and re-laid out every row for it (8.5 ms of main thread per event). Here
/// 1. the list is a flat array of entries (section header, group header, row) with fixed
///    heights, so every position is arithmetic, nothing is measured and nothing is estimated;
/// 2. only the rows near the viewport have views, recycled from three pools like the chat feed;
/// 3. the controller observes exactly what the list draws (`Observe.values`), rebuilds the entry
///    array, diffs it by id and re-configures only the views whose entry changed;
/// 4. hover is one tracking area on the document view: the controller finds the row by
///    arithmetic and flips a layer colour on that row alone, no other row is touched;
/// 5. all mouse handling lives in the document view (rows are passive), so a click, a drag and a
///    context menu never depend on which subview is under the cursor.

// MARK: - Entries

struct SidebarEntry: Equatable {
    struct Header: Equatable {
        var sectionId: String
        var title: String
        var collapsed: Bool
        var groupBy: String
        var sortBy: String
        var ascending: Bool
        var hasOwnOrder: Bool
    }

    struct Row: Equatable {
        var session: SessionSummary
        var depth: Int
        var hasChildren: Bool
        var expanded: Bool
        var inPinned: Bool
        var hidden: SidebarTree.HiddenSummary
        var isActive: Bool
        var unreadFromTab: Bool
        var sectionId: String
        var hasAutoResume: Bool = false

        private var isRunning: Bool { session.status == .running || session.status == .starting }
        /// scheduled (when not running) > error > awaiting > running > unread.
        var dot: String? {
            if hasAutoResume && !isRunning { return "scheduled" }
            if session.dot == "error" { return "error" }
            if session.hasPendingPermission || session.dot == "awaiting" || hidden.waiting > 0 { return "awaiting" }
            if isRunning { return "running" }
            if session.dot == "ready" || unreadFromTab { return "ready" }
            return nil
        }
    }

    enum Kind: Equatable {
        case header(Header)
        case group(String)
        case row(Row)
    }

    let id: String
    let kind: Kind
}

/// Geometry from Claude.app's dframe sidebar (CSS px, zoomed): row 32, radius 8, 20 per nesting
/// level, leading slot 28 (pinned `</>`), trailing control 24, iconless pad 10; section header 40
/// with 16 above, group header 28 with 8 above; 2 between entries, 8 at the sides and the bottom.
struct SidebarMetrics {
    let rowH = 32.z, radius = 8.z, indent = 20.z, control = 24.z, slot = 28.z, pad = 10.z
    let headerH = 40.z, headerTop = 16.z, groupH = 28.z
    let spacing = 2.z, side = 8.z, bottom = 8.z
    func height(_ e: SidebarEntry) -> CGFloat {
        switch e.kind {
        case .header: return headerH
        case .group: return groupH
        case .row: return rowH
        }
    }
}

// MARK: - Glyph

/// One Anthropicons glyph as a vector layer: no bitmap, no SwiftUI, recoloured in `updateLayer`.
final class GlyphView: NSView {
    private let shape = CAShapeLayer()
    private var px: CGFloat
    private(set) var glyph: CI
    var tint: NSColor { didSet { needsDisplay = true } }

    init(_ glyph: CI, px: CGFloat, tint: NSColor = ClaudeTheme.textSecondaryNS) {
        self.glyph = glyph
        self.px = px
        self.tint = tint
        super.init(frame: NSRect(x: 0, y: 0, width: px.z, height: px.z))
        wantsLayer = true
        layer?.addSublayer(shape)
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func set(_ glyph: CI) {
        guard glyph != self.glyph else { return }
        self.glyph = glyph
        rebuild()
    }

    private func rebuild() {
        shape.path = ClaudeIconFont.path(glyph, px: px, stroke: nil)
        shape.frame = CGRect(x: 0, y: 0, width: px.z, height: px.z)
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { shape.fillColor = tint.cgColor }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        shape.contentsScale = window?.backingScaleFactor ?? 2
    }
}

/// A label that never takes the mouse.
final class SidebarLabel: NSTextField {
    init(font: NSFont, color: NSColor) {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        lineBreakMode = .byTruncatingTail
        maximumNumberOfLines = 1
        usesSingleLineMode = true
        cell?.truncatesLastVisibleLine = true
        self.font = font
        textColor = color
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// The width the label needs to show its whole text (the cell's own padding included).
    func textWidth() -> CGFloat { ceil(cell?.cellSize.width ?? intrinsicContentSize.width) }
    override func isAccessibilityElement() -> Bool { false }
}

/// A button the accessibility tree exposes inside a row (the nested-sessions chevron, the menu).
final class AXPart: NSAccessibilityElement {
    var press: () -> Void = {}
    override func accessibilityPerformPress() -> Bool { press(); return true }
}

// MARK: - Row views

/// Common base: a layer-backed, passive view that knows its entry's id and draws the background
/// through `updateLayer` (appearance changes redraw by themselves).
class SidebarEntryView: NSView {
    let m = SidebarMetrics()
    var entryId = ""
    weak var controller: SidebarListController?
    var hovered = false { didSet { if hovered != oldValue { hoverChanged() } } }
    var dropTarget = false { didSet { if dropTarget != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError() }

    func hoverChanged() { needsDisplay = true }
    /// The pointer moved inside this entry (view coordinates).
    func pointerMoved(_ p: NSPoint) {}
    override func prepareForReuse() { super.prepareForReuse(); hovered = false; dropTarget = false }
    /// What a click at `p` does.
    func click(at p: NSPoint) {}
    func menuFrame() -> NSRect? { nil }

    /// The accessibility elements handed out last time: the system does not keep them alive.
    var axParts: [AXPart] = []
    /// A button in the accessibility tree at `rect` (view coordinates).
    func axButton(_ label: String, _ rect: NSRect, press: @escaping () -> Void) -> AXPart {
        let el = AXPart()
        axParts.append(el)
        el.setAccessibilityRole(.button)
        el.setAccessibilityLabel(label)
        el.setAccessibilityParent(self)
        if let win = window { el.setAccessibilityFrame(win.convertToScreen(convert(rect, to: nil))) }
        el.press = press
        return el
    }
}

final class SidebarRowView: SidebarEntryView {
    private(set) var data: SidebarEntry.Row?
    private let title = SidebarLabel(font: ClaudeFonts.nsFont(size: ClaudeType.heading.size, cssWeight: 400), color: ClaudeTheme.textPrimaryNS)
    private let chevron = GlyphView(.caretRight, px: 12)
    private let code = GlyphView(.code, px: 20)
    private let pr = GlyphView(.gitPullRequest, px: 16)
    private let prCount = SidebarLabel(font: ClaudeFonts.nsFont(size: ClaudeType.footnote.size, cssWeight: 400), color: ClaudeTheme.textSecondaryNS)
    private let status = GlyphView(.warning, px: 16)
    private let dot = CALayer()
    private let dots = GlyphView(.dotsHorizontal, px: 16)
    private var menuHot = false { didSet { if menuHot != oldValue { needsDisplay = true } } }
    private var titleW: CGFloat = 0
    private var countW: CGFloat = 0
    private let menuFill = CALayer()
    private let probe = ProbeNSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        prCount.font = NSFont.monospacedDigitSystemFont(ofSize: ClaudeType.footnote.size, weight: .regular)
        for v in [title, chevron, code, pr, prCount, status, dots] as [NSView] { addSubview(v) }
        menuFill.cornerRadius = 6.z
        layer?.insertSublayer(menuFill, at: 0)
        dot.cornerRadius = 3.z
        layer?.addSublayer(dot)
        if TestHooks.enabled {
            // `t.sh parity sidebar` measures the row's live frame and declared radius.
            probe.name = "sidebar.row"
            probe.declared = ["radius": Double(m.radius / UIZoom.factor)]
            ParityProbe.probes.add(probe)
            addSubview(probe)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var showsMenu: Bool { hovered || (data?.isActive ?? false) }

    func configure(_ d: SidebarEntry.Row) {
        data = d
        title.stringValue = d.session.title
        titleW = title.textWidth()
        code.isHidden = !(d.inPinned && d.depth == 0)
        chevron.isHidden = !d.hasChildren
        chevron.set(d.expanded ? .caretDown : .caretRight)
        let prGlyph = Self.prGlyph(d.session.prState)
        pr.isHidden = prGlyph == nil
        if let g = prGlyph { pr.set(g.glyph); pr.tint = g.color }
        let showCount = prGlyph != nil && d.session.prCount > 1
        prCount.isHidden = !showCount
        if showCount { prCount.stringValue = "\(d.session.prCount)"; countW = prCount.textWidth() }
        switch d.dot {
        case "error":
            let e = Self.errorGlyph(d.session.errorCategory)
            status.set(e.glyph); status.tint = e.color
            status.isHidden = false
        case "scheduled":
            status.set(.clock); status.tint = DT.C.cdsTextAccentNS
            status.isHidden = false
        default:
            status.isHidden = true
        }
        let running = d.dot == "running"
        if running {
            if dot.animation(forKey: "blink") == nil {
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 0.3
                a.toValue = 1.0
                a.duration = 0.6
                a.autoreverses = true
                a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                dot.add(a, forKey: "blink")
            }
        } else {
            dot.removeAnimation(forKey: "blink")
        }
        refreshStyle()
        needsLayout = true
        needsDisplay = true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        menuHot = false
        dot.removeAnimation(forKey: "blink")
    }

    override func hoverChanged() {
        if !hovered { menuHot = false }
        refreshStyle()
        needsLayout = true
        needsDisplay = true
    }

    private func refreshStyle() {
        let strong = (data?.isActive ?? false) || hovered
        title.textColor = strong ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textPrimaryNS.withAlphaComponent(0.92)
        let showMenu = showsMenu
        dots.isHidden = !showMenu
        let hideStatus = showMenu
        let glyphStatus = data?.dot == "error" || data?.dot == "scheduled"
        if hideStatus { status.isHidden = true; pr.isHidden = true; prCount.isHidden = true }
        else if let d = data {
            status.isHidden = !glyphStatus
            let g = Self.prGlyph(d.session.prState)
            pr.isHidden = g == nil
            prCount.isHidden = !(g != nil && d.session.prCount > 1)
        }
        dot.isHidden = hideStatus || glyphStatus || data?.dot == nil
    }

    // Layout: every x is arithmetic from the constants.
    override func layout() {
        super.layout()
        probe.frame = bounds
        guard let d = data else { return }
        let h = bounds.height, w = bounds.width
        func mid(_ side: CGFloat) -> CGFloat { ((h - side) / 2).rounded() }

        // Trailing slot (min 24): PR glyph and status mark, swapped for the "..." button on hover.
        let prW: CGFloat = Self.prGlyph(d.session.prState) == nil ? 0 : (16.z + (d.session.prCount > 1 ? 2.z + countW : 0))
        let glyphStatus = d.dot == "error" || d.dot == "scheduled"
        let statusW: CGFloat = glyphStatus ? 16.z : (d.dot == nil ? 0 : 6.z)
        let gap: CGFloat = prW > 0 && statusW > 0 ? 6.z : 0
        let trailW = max(m.control, prW + gap + statusW)
        let right = w - 4.z
        var tx = right - (prW + gap + statusW)
        if prW > 0 {
            pr.frame = NSRect(x: tx, y: mid(16.z), width: 16.z, height: 16.z)
            if d.session.prCount > 1 {
                let lh = ceil(prCount.intrinsicContentSize.height)
                prCount.frame = NSRect(x: tx + 18.z, y: mid(lh), width: countW, height: lh)
            }
            tx += prW + gap
        }
        if glyphStatus { status.frame = NSRect(x: tx, y: mid(16.z), width: 16.z, height: 16.z) }
        else if statusW > 0 { dot.frame = CGRect(x: tx, y: mid(6.z), width: 6.z, height: 6.z) }
        dots.frame = NSRect(x: right - m.control + (m.control - 16.z) / 2, y: mid(16.z), width: 16.z, height: 16.z)
        menuFill.frame = NSRect(x: right - m.control, y: mid(m.control), width: m.control, height: m.control)

        // Leading: nesting indent, the pinned `</>` slot, then title and chevron.
        var x = m.pad + CGFloat(d.depth) * m.indent
        if d.inPinned && d.depth == 0 {
            code.frame = NSRect(x: x, y: mid(20.z), width: 20.z, height: 20.z)
            x += m.slot
        }
        let avail = right - trailW - 4.z - x
        let chevW: CGFloat = d.hasChildren ? 16.z + 4.z : 0
        let tw = max(0, min(titleW, avail - chevW))
        let lh = ceil(title.intrinsicContentSize.height)
        title.frame = NSRect(x: x, y: mid(lh), width: tw, height: lh)
        if d.hasChildren { chevron.frame = NSRect(x: x + tw + 4.z + 2.z, y: mid(12.z), width: 12.z, height: 12.z) }
    }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = m.radius
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let active = data?.isActive ?? false
            let fill: NSColor = dropTarget ? DT.C.cdsFillGhostSelectedNS : (active ? DT.C.cdsFillGhostSelectedNS : (hovered ? DT.C.cdsFillGhostHoverNS : .clear))
            layer.backgroundColor = fill.cgColor
            switch data?.dot {
            case "awaiting": dot.backgroundColor = DT.C.cdsFillWarningNS.cgColor
            case "ready": dot.backgroundColor = DT.C.cdsFillAccentNS.cgColor
            case "running": dot.backgroundColor = DT.C.cdsSolidMutedNS.cgColor
            default: break
            }
            menuFill.backgroundColor = (menuHot && showsMenu ? DT.C.cdsFillGhostHoverNS : .clear).cgColor
        }
    }

    // Regions (view coordinates)
    private var chevronRect: NSRect? {
        guard data?.hasChildren == true else { return nil }
        return chevron.frame.insetBy(dx: -2.z, dy: -(16.z - 12.z) / 2 - 4.z)
    }

    override func menuFrame() -> NSRect? {
        guard showsMenu else { return nil }
        return NSRect(x: bounds.width - 4.z - m.control, y: (bounds.height - m.control) / 2, width: m.control, height: m.control)
    }

    override func pointerMoved(_ p: NSPoint) {
        menuHot = menuFrame()?.contains(p) ?? false
    }

    override func click(at p: NSPoint) {
        guard let d = data, let c = controller else { return }
        if let r = menuFrame(), r.contains(p) {
            c.showMenu(sessionMenu(d), from: self, rect: r)
        } else if let r = chevronRect, r.contains(p) {
            c.toggleFamily(d)
        } else {
            c.open(d.session)
        }
    }

    func sessionMenu(_ d: SidebarEntry.Row) -> NSMenu? {
        controller.map { SidebarMenus.session($0.state, d) }
    }

    // Accessibility: a group of sibling buttons, as the SwiftUI row was: the whole-row open button
    // named by the title, the nested-sessions chevron and the "..." menu.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityChildren() -> [Any]? {
        guard let d = data else { return [] }
        axParts.removeAll()
        var out: [Any] = [axButton(d.session.title, bounds) { [weak self] in self?.controller?.open(d.session) }]
        if d.hasChildren, let r = chevronRect {
            out.append(axButton(d.expanded ? "Hide nested sessions" : d.hidden.showLabel, r) { [weak self] in self?.controller?.toggleFamily(d) })
        }
        if let r = menuFrame() {
            out.append(axButton("More options", r) { [weak self] in
                guard let self, let c = self.controller else { return }
                c.showMenu(self.sessionMenu(d), from: self, rect: r)
            })
        }
        return out
    }

    static func errorGlyph(_ category: String?) -> (glyph: CI, color: NSColor) {
        switch category {
        case "rate_limit": return (.usageGaugeHigh, DT.C.cdsTextDangerNS)
        case "network_error", "bridge_offline", "bridge_computer_unreachable", "bridge_host_exit", "session_host_waiting":
            return (.cloudSlash, DT.C.cdsTextSecondaryNS)
        default: return (.warning, DT.C.cdsTextDangerNS)
        }
    }

    static func prGlyph(_ state: String?) -> (glyph: CI, color: NSColor)? {
        switch state {
        case "open": return (.gitPullRequest, DT.C.cdsTextGitAddedNS)
        case "merged": return (.gitMergedSimple, DT.C.cdsTextGitMergedNS)
        case "closed": return (.gitPullRequestClosed, DT.C.cdsTextGitClosedNS)
        case "draft": return (.gitPullRequestDraft, DT.C.cdsTextGitDraftNS)
        default: return nil
        }
    }
}

/// Section header: 13 px text-secondary, chevron right after the label, 16 px above. On hover a
/// 24 px "Group and sort" button (FilterLines) shows at the end (`data-row-action` in the original).
final class SidebarHeaderView: SidebarEntryView {
    private(set) var data: SidebarEntry.Header?
    private let title = SidebarLabel(font: ClaudeFonts.nsFont(size: ClaudeType.body.size, cssWeight: 400), color: ClaudeTheme.textSecondaryNS)
    private let caret = GlyphView(.caretDown, px: 12)
    private let filter = GlyphView(.filterLines, px: 16)
    private var filterHot = false { didSet { if filterHot != oldValue { needsDisplay = true } } }
    private var titleW: CGFloat = 0
    private let filterFill = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        filterFill.cornerRadius = 6.z
        layer?.insertSublayer(filterFill, at: 0)
        for v in [title, caret, filter] as [NSView] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ d: SidebarEntry.Header) {
        data = d
        title.stringValue = d.title
        titleW = title.textWidth()
        caret.set(d.collapsed ? .caretRight : .caretDown)
        refreshStyle()
        needsLayout = true
    }

    override func prepareForReuse() { super.prepareForReuse(); filterHot = false }
    override func hoverChanged() { if !hovered { filterHot = false }; refreshStyle(); needsDisplay = true }

    private func refreshStyle() {
        let c = hovered ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textSecondaryNS
        title.textColor = c
        caret.tint = c
        filter.isHidden = !hovered
    }

    private var contentMid: CGFloat { m.headerTop + (m.headerH - m.headerTop) / 2 }

    override func layout() {
        super.layout()
        let lh = ceil(title.intrinsicContentSize.height)
        let maxW = bounds.width - m.pad - 4.z - m.control - 4.z - 12.z - 4.z
        let tw = max(0, min(titleW, maxW))
        title.frame = NSRect(x: m.pad, y: (contentMid - lh / 2).rounded(), width: tw, height: lh)
        caret.frame = NSRect(x: m.pad + tw + 4.z, y: (contentMid - 6.z).rounded(), width: 12.z, height: 12.z)
        filter.frame = NSRect(x: bounds.width - 4.z - m.control + (m.control - 16.z) / 2, y: (contentMid - 8.z).rounded(), width: 16.z, height: 16.z)
        filterFill.frame = NSRect(x: bounds.width - 4.z - m.control, y: contentMid - m.control / 2, width: m.control, height: m.control)
    }

    override func menuFrame() -> NSRect? {
        guard hovered else { return nil }
        return NSRect(x: bounds.width - 4.z - m.control, y: contentMid - m.control / 2, width: m.control, height: m.control)
    }

    override func pointerMoved(_ p: NSPoint) { filterHot = menuFrame()?.contains(p) ?? false }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.clear.cgColor
            let on = filterHot && hovered
            filterFill.backgroundColor = (on ? DT.C.cdsFillGhostHoverNS : .clear).cgColor
        }
    }

    override func click(at p: NSPoint) {
        guard let d = data, let c = controller else { return }
        if let r = menuFrame(), r.contains(p) {
            c.showMenu(SidebarMenus.section(c.state, d), from: self, rect: r)
        } else {
            c.toggleSection(d)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityChildren() -> [Any]? {
        guard let d = data else { return [] }
        axParts.removeAll()
        let toggle = axButton(d.title, bounds) { [weak self] in self?.controller?.toggleSection(d) }
        toggle.setAccessibilityHelp(d.collapsed ? "Expand section" : "Collapse section")
        var out: [Any] = [toggle]
        if let r = menuFrame() {
            out.append(axButton("Group and sort", r) { [weak self] in
                guard let self, let c = self.controller else { return }
                c.showMenu(SidebarMenus.section(c.state, d), from: self, rect: r)
            })
        }
        return out
    }
}

/// Sub-header of a grouped section: 13 px text-secondary, bottom aligned in 28 px under 8 px.
final class SidebarGroupView: SidebarEntryView {
    private let title = SidebarLabel(font: ClaudeFonts.nsFont(size: ClaudeType.body.size, cssWeight: 400), color: ClaudeTheme.textSecondaryNS)

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(title)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ text: String) {
        title.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let lh = ceil(title.intrinsicContentSize.height)
        title.frame = NSRect(x: m.pad, y: bounds.height - lh, width: max(0, bounds.width - m.pad), height: lh)
    }

    override func updateLayer() { layer?.backgroundColor = NSColor.clear.cgColor }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { title.stringValue }
}

// MARK: - Document view: all mouse handling

final class SidebarDocView: NSView {
    weak var controller: SidebarListController?
    static let dragType = NSPasteboard.PasteboardType("app.clust.sidebar-row")
    private var down: (point: NSPoint, index: Int)?
    private var dragging = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([Self.dragType])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ s: NSSize) {
        let w = frame.width
        super.setFrameSize(s)
        if abs(w - s.width) > 0.5 { controller?.widthChanged() }
    }

    /// Rows pass clicks to this view (their hitTest is nil), so the accessibility hit test, which follows
    /// hitTest, stopped at the scroll area: pointing VoiceOver (or the behaviour contract) at a row
    /// found no row. The row's own elements answer instead, the smallest under the point.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        nonisolated(unsafe) var hit: NSObject?
        MainActor.assumeIsolated {
            guard let win = window else { return }
            let p = convert(win.convertPoint(fromScreen: point), from: nil)
            for case let row as SidebarEntryView in subviews where !row.isHidden && row.frame.contains(p) {
                let parts = (row.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
                    .filter { NSPointInRect(point, $0.accessibilityFrame()) }
                let size = { (e: NSAccessibilityElement) in e.accessibilityFrame().width * e.accessibilityFrame().height }
                hit = parts.min { size($0) < size($1) } ?? row
                return
            }
        }
        return hit ?? super.accessibilityHitTest(point)
    }

    override func mouseMoved(with e: NSEvent) { controller?.hover(at: convert(e.locationInWindow, from: nil)) }
    override func mouseEntered(with e: NSEvent) { controller?.hover(at: convert(e.locationInWindow, from: nil)) }
    override func mouseExited(with e: NSEvent) { controller?.hover(at: nil) }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        dragging = false
        down = controller?.index(at: p).map { (p, $0) }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let d = down, !dragging else { return }
        let p = convert(e.locationInWindow, from: nil)
        guard hypot(p.x - d.point.x, p.y - d.point.y) > 4 else { return }
        if controller?.beginDrag(index: d.index, event: e, source: self) == true { dragging = true }
    }

    override func mouseUp(with e: NSEvent) {
        defer { down = nil; dragging = false }
        guard !dragging, let d = down else { return }
        controller?.click(index: d.index, at: convert(e.locationInWindow, from: nil))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        controller?.contextMenu(at: convert(event.locationInWindow, from: nil))
    }

    // Reorder: another row of the same section dropped on a top-level row.
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { dragOver(s) }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation { dragOver(s) }
    override func draggingExited(_ s: NSDraggingInfo?) { controller?.setDropTarget(nil) }
    override func draggingEnded(_ s: NSDraggingInfo) { controller?.setDropTarget(nil) }
    private func dragOver(_ s: NSDraggingInfo) -> NSDragOperation {
        controller?.dragOver(convert(s.draggingLocation, from: nil)) ?? []
    }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        controller?.drop(at: convert(s.draggingLocation, from: nil)) ?? false
    }
}

extension SidebarDocView: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .move }
}

// MARK: - Controller

@MainActor
final class SidebarListController: NSObject {
    let state: AppState
    let scrollView = NSScrollView()
    private let doc = SidebarDocView()
    private let m = SidebarMetrics()

    private(set) var entries: [SidebarEntry] = []
    private var index: [String: Int] = [:]
    private var tops: [CGFloat] = []
    private var live: [String: SidebarEntryView] = [:]
    private var rowPool: [SidebarRowView] = []
    private var headerPool: [SidebarHeaderView] = []
    private var groupPool: [SidebarGroupView] = []
    private var hoverId: String?
    private var dropId: String?
    private var dragKey: String?
    private var dragSection: String?
    private var cancellables = Set<AnyCancellable>()
    /// The list on screen (test hooks).
    static weak var current: SidebarListController?

    // The built tree, kept until the session list, the sidebar model or the filter changes.
    private var treeRevision = -1
    private var treeQuery = ""
    private var treeProject: String?
    private var tree: [SidebarTree.Item] = []

    init(state: AppState) {
        self.state = state
        super.init()
        Self.current = self
        doc.controller = self
        doc.autoresizingMask = [.width]
        scrollView.documentView = doc
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.drawsBackground = false
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        Observe.values({ [weak self] in self?.buildEntries() ?? [] }) { [weak self] in self?.apply($0) }
        if TestHooks.hoverChannel {
            TestHoverPoint.shared.$point.sink { [weak self] p in
                guard let self, let win = self.doc.window else { return }
                guard let p else { self.hover(at: nil); return }
                self.hover(at: self.doc.convert(NSPoint(x: p.x, y: win.frame.height - p.y), from: nil))
            }.store(in: &cancellables)
        }
    }

    // MARK: data

    private func treeItems() -> [SidebarTree.Item] {
        if treeRevision != state.sidebarRevision || treeQuery != state.searchQuery || treeProject != state.selectedProjectFilter {
            treeRevision = state.sidebarRevision
            treeQuery = state.searchQuery
            treeProject = state.selectedProjectFilter
            tree = SidebarTree.items(sessions: state.filteredSessions, model: state.sidebar)
        }
        return tree
    }

    /// Everything the list draws is read here, so Observation re-runs it for exactly those inputs.
    private func buildEntries() -> [SidebarEntry] {
        let items = treeItems()
        let active = state.activeSessionId
        let unread = state.unreadTabSessionIds
        let armed = AutoResumeStore.shared.armedSessionIds
        let order = state.sidebar.order
        return items.map { item in
            switch item.content {
            case .header(let s):
                return SidebarEntry(id: item.id, kind: .header(.init(
                    sectionId: s.id, title: item.title, collapsed: s.collapsed, groupBy: s.groupBy, sortBy: s.sortBy,
                    ascending: s.ascending, hasOwnOrder: !(order[s.id] ?? []).isEmpty)))
            case .groupHeader(let label):
                return SidebarEntry(id: item.id, kind: .group(label))
            case .row(let n):
                return SidebarEntry(id: item.id, kind: .row(.init(
                    session: n.session, depth: n.depth, hasChildren: n.childCount > 0, expanded: n.childCount > 0 && !n.collapsed,
                    inPinned: n.inPinned, hidden: n.hidden, isActive: active == n.session.sessionId,
                    unreadFromTab: unread.contains(n.session.sessionId), sectionId: n.sectionId,
                    hasAutoResume: armed.contains(n.session.sessionId))))
            }
        }
    }

    private func apply(_ new: [SidebarEntry]) {
        guard new != entries else { return }
        let old = entries
        let oldIndex = index
        entries = new
        index = Dictionary(new.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        recomputeTops()
        for (id, view) in live {
            guard let i = index[id] else { recycle(id); continue }
            if let o = oldIndex[id], old[o] != new[i] { configure(view, new[i]) }
            view.frame = frame(of: i)
        }
        layoutVisible()
        if let h = hoverId, index[h] == nil { hoverId = nil }
    }

    private func recomputeTops() {
        var y: CGFloat = 0
        tops = entries.map { e in
            defer { y += m.height(e) + m.spacing }
            return y
        }
        let total = max(0, y - m.spacing) + m.bottom
        let w = scrollView.contentView.bounds.width
        if abs(doc.frame.height - total) > 0.5 || abs(doc.frame.width - w) > 0.5 {
            doc.setFrameSize(NSSize(width: w, height: max(total, scrollView.contentView.bounds.height)))
        }
    }

    private func frame(of i: Int) -> NSRect {
        NSRect(x: m.side, y: tops[i], width: max(0, doc.bounds.width - 2 * m.side), height: m.height(entries[i]))
    }

    // MARK: views

    @objc private func scrolled() {
        layoutVisible()
        refreshHoverFromPointer()
    }

    func widthChanged() {
        for (id, v) in live { if let i = index[id] { v.frame = frame(of: i) } }
        layoutVisible()
    }

    private func visibleRange() -> Range<Int> {
        guard !entries.isEmpty else { return 0..<0 }
        let vis = scrollView.contentView.bounds
        let lo = vis.minY - 120.z, hi = vis.maxY + 120.z
        var a = 0, b = entries.count
        while a < b { let mid = (a + b) / 2; if tops[mid] + m.height(entries[mid]) < lo { a = mid + 1 } else { b = mid } }
        var end = a
        while end < entries.count && tops[end] <= hi { end += 1 }
        return a..<end
    }

    private func layoutVisible() {
        let r = visibleRange()
        for (id, _) in live { if let i = index[id], !r.contains(i) { recycle(id) } }
        for i in r where live[entries[i].id] == nil {
            let v = dequeue(entries[i])
            v.entryId = entries[i].id
            v.controller = self
            v.frame = frame(of: i)
            configure(v, entries[i])
            v.hovered = entries[i].id == hoverId
            v.dropTarget = entries[i].id == dropId
            live[entries[i].id] = v
            doc.addSubview(v)
        }
    }

    private func dequeue(_ e: SidebarEntry) -> SidebarEntryView {
        switch e.kind {
        case .row: return rowPool.popLast() ?? SidebarRowView()
        case .header: return headerPool.popLast() ?? SidebarHeaderView()
        case .group: return groupPool.popLast() ?? SidebarGroupView()
        }
    }

    private func recycle(_ id: String) {
        guard let v = live.removeValue(forKey: id) else { return }
        v.removeFromSuperview()
        v.prepareForReuse()
        switch v {
        case let r as SidebarRowView: rowPool.append(r)
        case let h as SidebarHeaderView: headerPool.append(h)
        case let g as SidebarGroupView: groupPool.append(g)
        default: break
        }
    }

    private func configure(_ v: SidebarEntryView, _ e: SidebarEntry) {
        switch (v, e.kind) {
        case (let r as SidebarRowView, .row(let d)): r.configure(d)
        case (let h as SidebarHeaderView, .header(let d)): h.configure(d)
        case (let g as SidebarGroupView, .group(let t)): g.configure(t)
        default: break
        }
    }

    // MARK: hover

    /// Entry index under a document point (the 2 pt gaps belong to none).
    func index(at p: NSPoint) -> Int? {
        guard !entries.isEmpty, p.x >= m.side, p.x <= doc.bounds.width - m.side else { return nil }
        var a = 0, b = entries.count
        while a < b { let mid = (a + b) / 2; if tops[mid] + m.height(entries[mid]) <= p.y { a = mid + 1 } else { b = mid } }
        guard a < entries.count, p.y >= tops[a] else { return nil }
        return a
    }

    func hover(at p: NSPoint?) {
        let i = p.flatMap { index(at: $0) }
        let id = i.map { entries[$0].id }
        if id != hoverId {
            if let o = hoverId { live[o]?.hovered = false }
            hoverId = id
            if let n = id { live[n]?.hovered = true }
        }
        if let i, let p, let v = live[entries[i].id] { v.pointerMoved(doc.convert(p, to: v)) }
    }

    /// Test hook: sweep the pointer down and up the list `steps` times (one row per step) and time each
    /// hover change including the display flush of the window.
    func hoverBench(steps: Int, in win: NSWindow) -> String {
        guard !entries.isEmpty else { return "err empty" }
        var times: [Double] = []
        for k in 0..<steps {
            let i = k % entries.count
            guard let v = live[entries[i].id] else { continue }
            let p = NSPoint(x: v.frame.midX, y: v.frame.midY)
            let t0 = CACurrentMediaTime()
            hover(at: p)
            win.contentView?.layoutSubtreeIfNeeded()
            win.displayIfNeeded()
            times.append((CACurrentMediaTime() - t0) * 1000)
        }
        hover(at: nil)
        guard !times.isEmpty else { return "err no visible rows" }
        times.sort()
        return String(format: "ok hover n=%d median=%.3f ms p95=%.3f max=%.3f", times.count, times[times.count / 2], times[Int(Double(times.count) * 0.95)], times.last ?? 0)
    }

    private func refreshHoverFromPointer() {
        guard let win = doc.window, !TestHooks.hoverChannel else { return }
        let p = doc.convert(win.mouseLocationOutsideOfEventStream, from: nil)
        hover(at: doc.visibleRect.contains(p) ? p : nil)
    }

    // MARK: actions

    func open(_ s: SessionSummary) { state.openSession(s) }
    func toggleFamily(_ d: SidebarEntry.Row) { state.sidebarEdit("family_collapsed", key: d.session.key, flag: d.expanded) }
    func toggleSection(_ d: SidebarEntry.Header) { state.sidebarEdit("section_collapsed", key: d.sectionId, flag: !d.collapsed) }

    func showMenu(_ menu: NSMenu?, from v: NSView, rect: NSRect) {
        guard let menu else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY + 2), in: v)
    }

    func click(index i: Int, at p: NSPoint) {
        guard i < entries.count, let v = live[entries[i].id] else { return }
        v.click(at: doc.convert(p, to: v))
    }

    func contextMenu(at p: NSPoint) -> NSMenu? {
        guard let i = index(at: p) else { return nil }
        switch entries[i].kind {
        case .row(let d): return SidebarMenus.session(state, d)
        case .header(let d): return SidebarMenus.section(state, d)
        case .group: return nil
        }
    }

    // MARK: reorder

    func beginDrag(index i: Int, event: NSEvent, source: SidebarDocView) -> Bool {
        guard i < entries.count, case .row(let d) = entries[i].kind, d.depth == 0, let v = live[entries[i].id] else { return false }
        dragKey = d.session.key
        dragSection = d.sectionId
        let item = NSPasteboardItem()
        item.setString(d.session.key, forType: SidebarDocView.dragType)
        let di = NSDraggingItem(pasteboardWriter: item)
        let size = v.bounds.size
        let img = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            v.layer?.render(in: ctx)
            return true
        }
        di.setDraggingFrame(v.frame, contents: img)
        source.beginDraggingSession(with: [di], event: event, source: source)
        return true
    }

    func dragOver(_ p: NSPoint) -> NSDragOperation {
        guard let i = index(at: p), case .row(let d) = entries[i].kind, d.depth == 0,
              d.sectionId == dragSection, d.session.key != dragKey else { setDropTarget(nil); return [] }
        setDropTarget(entries[i].id)
        return .move
    }

    func setDropTarget(_ id: String?) {
        guard id != dropId else { return }
        if let o = dropId { live[o]?.dropTarget = false }
        dropId = id
        if let n = id { live[n]?.dropTarget = true }
    }

    func drop(at p: NSPoint) -> Bool {
        defer { setDropTarget(nil); dragKey = nil; dragSection = nil }
        guard let i = index(at: p), case .row(let d) = entries[i].kind, let moving = dragKey,
              let order = reorder(sectionId: d.sectionId, moving: moving, onto: d.session.key) else { return false }
        state.sidebarEdit("reorder", key: d.sectionId, name: order.joined(separator: ","))
        return true
    }

    /// New key order of a section after `moving` is dropped on `target`: the dragged row takes
    /// the target's place. Nil when either is not a top-level row of that section.
    func reorder(sectionId: String, moving: String, onto target: String) -> [String]? {
        var keys: [String] = []
        for e in entries {
            if case .row(let n) = e.kind, n.depth == 0, n.sectionId == sectionId { keys.append(n.session.key) }
        }
        guard let from = keys.firstIndex(of: moving), let to = keys.firstIndex(of: target), from != to else { return nil }
        keys.remove(at: from)
        keys.insert(moving, at: to)
        return keys
    }
}

// MARK: - Menus

/// A menu item that runs a closure (items target themselves, so no responder chain is involved).
private final class ActionItem: NSMenuItem {
    private var handler: (() -> Void)?
    init(_ title: String, key: String = "", checked: Bool = false, enabled: Bool = true, _ handler: @escaping () -> Void) {
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        self.handler = handler
        keyEquivalentModifierMask = []
        target = self
        state = checked ? .on : .off
        isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler?() }
}

@MainActor
enum SidebarMenus {
    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        items.forEach(menu.addItem)
        item.submenu = menu
        return item
    }

    /// Session menu ("..." and right click), items and order from Claude.app (docs/re/04 section 4).
    /// Single-key shortcuts as in the original.
    static func session(_ state: AppState, _ d: SidebarEntry.Row) -> NSMenu {
        let s = d.session
        let menu = NSMenu()
        menu.autoenablesItems = false
        let isNested = s.nestParentSessionId != nil && !state.sidebar.filedApart.contains(s.key)
        let needsAck = s.dot == "awaiting" || s.dot == "error"
        let current = state.sidebar.assignments[s.key].flatMap { id in state.sidebar.sections.first { $0.id == id } }
        let busy = s.status == .running || s.status == .starting

        var openIn: [NSMenuItem] = OpenInTargets.editors.map { e in
            ActionItem(e.name) { NSWorkspace.shared.open([URL(fileURLWithPath: s.cwd)], withApplicationAt: e.app, configuration: .init()) }
        }
        openIn.append(ActionItem("Terminal") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", "Terminal", s.cwd]
            try? p.run()
        })
        openIn.append(ActionItem("Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: s.cwd) })
        menu.addItem(submenu("Open in", openIn))
        menu.addItem(.separator())

        menu.addItem(ActionItem(s.isPinned ? "Unpin" : "Pin", key: "p") {
            state.updateMeta(sessionId: s.sessionId, projectId: s.projectId, pinned: !s.isPinned)
        })
        if needsAck {
            menu.addItem(ActionItem("Mark as completed", key: "u") { state.sidebarEdit("ack", key: s.key) })
        } else {
            menu.addItem(ActionItem(s.isUnread ? "Mark as read" : "Mark as unread", key: "u", enabled: !busy) {
                state.updateMeta(sessionId: s.sessionId, projectId: s.projectId, unread: !s.isUnread)
            })
        }
        menu.addItem(ActionItem("Rename", key: "r") {
            state.startRename(sessionId: s.sessionId, projectId: s.projectId, currentTitle: s.title)
        })
        menu.addItem(ActionItem("Fork", key: "f") {
            state.openSession(s)
            state.forkActiveSession()
        })
        if d.hasChildren {
            menu.addItem(ActionItem(d.expanded ? "Hide nested sessions" : "Show nested sessions") {
                state.sidebarEdit("family_collapsed", key: s.key, flag: d.expanded)
            })
        }
        menu.addItem(.separator())

        var move: [NSMenuItem] = state.sidebar.sections.filter { $0.kind == "manual" }.map { sec in
            ActionItem(sec.name, enabled: current?.id != sec.id) { state.sidebarEdit("assign", key: s.key, name: sec.name) }
        }
        if let cur = current {
            move.append(.separator())
            move.append(ActionItem("Remove from \(cur.name)") { state.sidebarEdit("assign", key: s.key, name: "") })
        }
        move.append(.separator())
        move.append(ActionItem("New section...") {
            state.newSectionDraft = ""
            state.showNewSectionSheet = true
        })
        menu.addItem(submenu("Move to section", move))

        if isNested {
            menu.addItem(ActionItem("Detach to top level", key: "g") { state.sidebarEdit("detach", key: s.key) })
        }
        menu.addItem(.separator())

        menu.addItem(ActionItem("Continue in cloud", enabled: false) {})
        menu.addItem(ActionItem("Keep computer awake", checked: state.keepComputerAwake) {
            state.keepComputerAwake.toggle()
        })
        if let armed = AutoResumeStore.shared.schedules[s.sessionId] {
            menu.addItem(ActionItem("Cancel auto-resume (\(AutoResumeStore.formatTargetTime(armed.resumeDate)))") {
                state.cancelAutoResume(sessionId: s.sessionId)
            })
        } else if !busy {
            let label = state.nextKnownResetDate(for: s.sessionId).map {
                "Auto-resume at \(AutoResumeStore.formatTargetTime($0.addingTimeInterval(AutoResumeStore.resetBufferSeconds)))"
            } ?? "Schedule auto-resume..."
            menu.addItem(ActionItem(label) {
                state.armAutoResumeForSession(s)
            })
        }
        menu.addItem(.separator())

        menu.addItem(ActionItem(s.isArchived ? "Unarchive" : "Archive", key: "a") {
            state.updateMeta(sessionId: s.sessionId, projectId: s.projectId, archived: !s.isArchived)
        })
        menu.addItem(ActionItem("Delete", key: "d") { state.deleteSession(s) })
        return menu
    }

    /// Test hook: item titles of both menus, built the way a click builds them.
    static func describe(_ state: AppState) -> String {
        func titles(_ m: NSMenu, _ depth: Int = 0) -> [String] {
            m.items.flatMap { i -> [String] in
                if i.isSeparatorItem { return ["-"] }
                let mark = (i.state == .on ? "[x] " : "") + (i.isEnabled ? "" : "(off) ") + (i.keyEquivalent.isEmpty ? "" : "{\(i.keyEquivalent)} ")
                return [String(repeating: "  ", count: depth) + mark + i.title] + (i.submenu.map { titles($0, depth + 1) } ?? [])
            }
        }
        let items = SidebarListController.current?.entries ?? []
        var rows: [SidebarEntry.Row] = []
        var heads: [SidebarEntry.Header] = []
        for e in items {
            if case .row(let d) = e.kind { rows.append(d) }
            if case .header(let d) = e.kind { heads.append(d) }
        }
        var out: [String] = []
        if let r = rows.first(where: { $0.hasChildren }) ?? rows.first {
            out += ["session menu for \(r.session.title)"] + titles(session(state, r))
        }
        if let h = heads.first {
            out += ["section menu for \(h.title)"] + titles(section(state, h))
        }
        return out.joined(separator: "\n")
    }

    /// "Group and sort" menu of a section (ion/c9dcacf2a): Group by (None, Date, Status), Sort by
    /// (Last updated, Date created, Name, plus Your order after a drag), Ascending / Descending and
    /// Reset to defaults. Choices live in the clone's overlay.
    static func section(_ state: AppState, _ d: SidebarEntry.Header) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let groupBy = ["date", "status", "folder"].contains(d.groupBy) ? d.groupBy : "none"
        let sortValue = d.hasOwnOrder ? "manual" : d.sortBy
        // The menu's Ascending / Descending (`j` in the original: Name reads A to Z as ascending).
        let displayedAscending = d.sortBy == "alpha" ? !d.ascending : d.ascending
        func set(_ field: String, _ value: String) {
            state.sidebarEdit("section_view", key: d.sectionId, name: "\(field)=\(value)")
        }

        var group = [("None", "none"), ("Date", "date"), ("Status", "status")]
        if groupBy == "folder" { group.append(("Folder", "folder")) }
        menu.addItem(submenu("Group by", group.map { t, v in ActionItem(t, checked: groupBy == v) { set("group_by", v) } }))

        var sort = [("Last updated", "recency"), ("Date created", "created"), ("Name", "alpha")]
        if d.hasOwnOrder { sort.append(("Your order", "manual")) }
        menu.addItem(submenu("Sort by", sort.map { t, v in ActionItem(t, checked: sortValue == v) { set("sort_by", v) } }))

        menu.addItem(.separator())
        for (t, asc) in [("Ascending", true), ("Descending", false)] {
            menu.addItem(ActionItem(t, checked: displayedAscending == asc, enabled: !d.hasOwnOrder) {
                set("ascending", String(d.sortBy == "alpha" ? !asc : asc))
            })
        }
        menu.addItem(.separator())
        let isDefault = groupBy == "none" && d.sortBy == "recency" && !d.ascending && !d.hasOwnOrder
        menu.addItem(ActionItem("Reset to defaults", enabled: !isDefault) { state.sidebarEdit("reset_section_view", key: d.sectionId) })
        return menu
    }
}

// MARK: - SwiftUI embedding

/// The list, embedded where the SwiftUI list was.
struct SidebarListView: NSViewRepresentable {
    @Environment(AppState.self) private var state

    @MainActor final class Coordinator { var controller: SidebarListController? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let c = SidebarListController(state: state)
        context.coordinator.controller = c
        return c.scrollView
    }
    func updateNSView(_ v: NSScrollView, context: Context) {}
}
